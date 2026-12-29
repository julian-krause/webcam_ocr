using OpenCvSharp;
using OpenCvSharp.Dnn;

namespace WebcamScanner;

public class ScanException(string message) : Exception(message);

/// Ecken im Uhrzeigersinn: oben links, oben rechts, unten rechts, unten links. Ursprung oben links.
public record Quad(Point2d[] Corners)
{
    public static double Cross(Point2d a, Point2d b) => a.X * b.Y - a.Y * b.X;
    public double Area => Math.Abs(Enumerable.Range(0, 4).Sum(i => Cross(Corners[i], Corners[(i + 1) % 4]))) / 2;
    public bool IsConvex => Enumerable.Range(0, 4).All(i =>
        Cross(Corners[(i + 1) % 4] - Corners[i], Corners[(i + 2) % 4] - Corners[(i + 1) % 4]) > 0);
    /// Hochkant im Querbild oder umgekehrt: so gehen bis zu 30 % der Auflösung verloren.
    public bool LiesAcross(double width, double height) =>
        Corners[0].DistanceTo(Corners[1]) > Corners[1].DistanceTo(Corners[2]) != width > height;
    public Quad Scaled(double x, double y) => new(Corners.Select(p => new Point2d(p.X * x, p.Y * y)).ToArray());
    public double MaxDistance(Quad other) => Corners.Zip(other.Corners, (a, b) => a.DistanceTo(b)).Max();
}

/// Blatt finden, entzerren, säubern. Gleiche Verfahren und Grenzwerte wie Document.swift, nur die grobe Suche
/// ersetzt Apples Vision durch Umrisse aus OpenCV und ein kleines neuronales Netz.
public static class Document
{
    const double A4 = 297.0 / 210;
    static bool NearA4(double aspect) => Math.Max(aspect, 1 / aspect) is >= 1.30 and <= 1.54;

    /// Ergebnis in Pixeln des Bildes. Certain = false: Kanten heben sich kaum vom Tisch ab.
    public static (Quad Quad, bool Certain) Locate(Mat photo)
    {
        double scale = Math.Min(1, 1600.0 / Math.Max(photo.Width, photo.Height));
        using var image = new Mat();
        Cv2.Resize(photo, image, new Size(), scale, scale, InterpolationFlags.Area);
        double w = image.Width, h = image.Height, side = Math.Max(w, h);

        var network = FromNetwork(image);
        var results = Candidates(image).Concat(network).AsParallel().Select(rough =>
        {
            var first = Refine(rough, image, 0.02 * side);
            // Grobe Lage zu ungenau (heller Tisch): weiter außen und innen suchen.
            if (first.Sides < 3) first = Refine(rough, image, 0.055 * side) is var far && far.Sides > first.Sides ? far : first;
            if (first.Sides < 2 || !first.Quad.IsConvex) return default;
            var fine = Refine(first.Quad, image, 0.008 * side);
            // Durchgehend belegte Kanten zählen am meisten; bei gleich guten gewinnt das Blatt, nicht der Kasten darauf.
            int solid = fine.Score < 1.6 ? 0 : fine.Sides; // lückenhafte, schwache Kanten sind keine
            return (fine.Quad, Sides: solid, Score: Math.Pow(fine.Score, 2) * Math.Sqrt(fine.Quad.Area / (w * h)));
        }).Where(r => r.Sides >= 3 && r.Quad.IsConvex).ToList();

        (Quad Quad, int Sides, double Score) best = results.OrderByDescending(r => r.Score).FirstOrDefault();
        if (best.Quad is null)
        {
            // Kaum Kontrast: dem Netz nur glauben, wenn alle Schwellen etwa dasselbe A4-förmige Viereck ergeben.
            if (network.Count < 3 || network.Any(q => q.MaxDistance(network[1]) > 0.07 * side) || network[1].Area < 0.1 * w * h
                || !network[1].IsConvex || !NearA4(TrueAspect(network[1], w, h))) throw new ScanException("Kein Blatt erkannt");
            best = (network[0], 0, 0); // niedrigste Schwelle = größter Umriss, schneidet nichts ab
        }

        // Abgeschnitten, wenn eine Ecke außerhalb liegt oder eine ganze Seite am Bildrand klebt.
        double margin = 0.01 * side;
        Func<Point2d, double>[] distances = [p => p.X, p => p.Y, p => w - p.X, p => h - p.Y];
        if (distances.Any(d => best.Quad.Corners.Any(p => d(p) <= -margin / 2) || best.Quad.Corners.Count(p => d(p) < margin) >= 2))
            throw new ScanException("Blatt ragt aus dem Bild");
        return (best.Quad.Scaled(photo.Width / w, photo.Height / h), best.Sides == 4);
    }

    /// Mögliche Blätter: viereckige Umrisse aus Kanten- und Helligkeitsbildern.
    static List<Quad> Candidates(Mat image)
    {
        double scale = Math.Min(1, 640.0 / Math.Max(image.Width, image.Height));
        using var small = new Mat();
        Cv2.Resize(image, small, new Size(), scale, scale, InterpolationFlags.Area);
        // Schließen löscht die Schrift, übrig bleibt die Papierfläche.
        using var kernel = Cv2.GetStructuringElement(MorphShapes.Ellipse, new Size(13, 13));
        using var plain = new Mat();
        Cv2.MorphologyEx(small, plain, MorphTypes.Close, kernel);
        Cv2.GaussianBlur(plain, plain, new Size(5, 5), 0);

        var masks = new List<Mat>();
        using var cross = Cv2.GetStructuringElement(MorphShapes.Rect, new Size(3, 3));
        foreach (var channel in plain.Split())
        {
            foreach (var low in new[] { 8, 20, 50 })
            {
                var edges = new Mat();
                Cv2.Canny(channel, edges, low, low * 2.5);
                Cv2.Dilate(edges, edges, cross);
                masks.Add(edges);
            }
            var bright = new Mat();
            double otsu = Cv2.Threshold(channel, bright, 0, 255, ThresholdTypes.Otsu);
            masks.Add(bright);
            var brighter = new Mat();
            Cv2.Threshold(channel, brighter, otsu + (255 - otsu) * 0.35, 255, ThresholdTypes.Binary);
            masks.Add(brighter);
            channel.Dispose();
        }

        var found = new List<Quad>();
        double total = small.Width * small.Height;
        foreach (var mask in masks)
        {
            Cv2.FindContours(mask, out Point[][] contours, out _, RetrievalModes.List, ContourApproximationModes.ApproxSimple);
            foreach (var contour in contours.Where(c => c.Length >= 4))
            {
                var hull = Cv2.ConvexHull(contour);
                if (Cv2.ContourArea(hull) < 0.06 * total) continue;
                if (Corners(hull) is { } quad && quad.Area > 0.06 * total && quad.Area < 0.995 * total) found.Add(quad);
            }
            mask.Dispose();
        }
        var unique = new List<Quad>();
        foreach (var quad in found.OrderByDescending(q => q.Area))
            if (unique.Count < 14 && unique.All(u => u.MaxDistance(quad) > 6)) unique.Add(quad);
        return unique.Select(q => q.Scaled(image.Width / (double)small.Width, image.Height / (double)small.Height))
            .ToList();
    }

    static readonly Net Network = CvDnn.ReadNetFromOnnx("models/u2netp.onnx")!;

    /// Vorschlag eines kleinen neuronalen Netzes (U²-Net-P): findet das Blatt auch, wenn der Umriss nicht geschlossen ist.
    static unsafe List<Quad> FromNetwork(Mat image)
    {
        const int n = 320;
        using var small = new Mat();
        Cv2.Resize(image, small, new Size(n, n), 0, 0, InterpolationFlags.Area);
        // Schrift und Glanzstreifen entfernen
        using var nine = Mat.Ones(9, 9, MatType.CV_8UC1).ToMat();
        using var five = Mat.Ones(5, 5, MatType.CV_8UC1).ToMat();
        Cv2.MorphologyEx(small, small, MorphTypes.Close, nine);
        Cv2.MorphologyEx(small, small, MorphTypes.Open, five);

        // Lichtverlauf als Ebene abziehen und Kontrast spreizen, sonst verschwindet weißes Papier auf hellem Tisch.
        byte* pixels = small.DataPointer; // 320 x 320 x 3, lückenlos
        var flat = new float[3 * n * n];
        double middle = (n - 1) / 2.0, spread = n * (n * (double)n * n - n) / 12;
        for (int c = 0; c < 3; c++)
        {
            double sum = 0, sx = 0, sy = 0;
            for (int y = 0; y < n; y++)
                for (int x = 0; x < n; x++) { double v = pixels[(y * n + x) * 3 + 2 - c]; sum += v; sx += v * (x - middle); sy += v * (y - middle); }
            for (int y = 0; y < n; y++)
                for (int x = 0; x < n; x++)
                    flat[(c * n + y) * n + x] = (float)(pixels[(y * n + x) * 3 + 2 - c] - sum / (n * n) - sx / spread * (x - middle) - sy / spread * (y - middle));
        }
        var sorted = flat.Order().ToArray();
        float low = sorted[(int)(0.03 * sorted.Length)], high = Math.Max(sorted[(int)(0.97 * sorted.Length)], low + 1);
        float[] mean = [0.485f, 0.456f, 0.406f], deviation = [0.229f, 0.224f, 0.225f];
        for (int i = 0; i < flat.Length; i++)
            flat[i] = (Math.Clamp((flat[i] - low) / (high - low), 0, 1) - mean[i / (n * n)]) / deviation[i / (n * n)];

        using var input = new Mat(new[] { 1, 3, n, n }, MatType.CV_32FC1);
        System.Runtime.InteropServices.Marshal.Copy(flat, 0, input.Data, flat.Length);
        using var result = new Mat();
        lock (Network) // Live-Bild und Aufnahme teilen sich das Netz
        {
            Network.SetInput(input);
            using var output = Network.Forward("");
            using var plane = output.Reshape(1, n);
            Cv2.Normalize(plane, result, 0, 255, NormTypes.MinMax, (int)MatType.CV_8UC1);
        }
        var quads = new List<Quad>();
        foreach (int level in new[] { 80, 128, 190 })
        {
            using var mask = new Mat();
            Cv2.Threshold(result, mask, level, 255, ThresholdTypes.Binary);
            Cv2.FindContours(mask, out Point[][] contours, out _, RetrievalModes.External, ContourApproximationModes.ApproxSimple);
            if (contours.MaxBy(c => Cv2.ContourArea(c)) is { Length: >= 4 } largest && Corners(Cv2.ConvexHull(largest)) is { } quad)
                quads.Add(quad.Scaled(image.Width / (double)n, image.Height / (double)n));
        }
        return quads;
    }

    /// Im Uhrzeigersinn, beginnend oben links.
    static Quad Ordered(Point2d[] p)
    {
        var center = (p[0] + p[1] + p[2] + p[3]) * 0.25;
        var ring = p.OrderBy(q => Math.Atan2(q.Y - center.Y, q.X - center.X)).ToArray();
        int start = Array.IndexOf(ring, ring.MinBy(q => q.X + q.Y));
        return new Quad(Enumerable.Range(0, 4).Select(i => ring[(start + i) % 4]).ToArray());
    }

    /// Vereinfacht einen Umriss auf vier Ecken, beginnend oben links.
    static Quad? Corners(Point[] hull)
    {
        double length = Cv2.ArcLength(hull, true);
        for (double e = 0.01; e < 0.09; e += 0.01)
        {
            var p = Cv2.ApproxPolyDP(hull, e * length, true);
            if (p.Length < 4) return null;
            if (p.Length > 4) continue;
            return Ordered(p.Select(q => new Point2d(q.X, q.Y)).ToArray());
        }
        return null;
    }

    /// Sucht quer zu jeder Seite nach Helligkeits- und Farbkanten und legt per RANSAC eine Gerade hindurch.
    /// Sides: wie viele der vier Seiten im Bild wirklich belegt sind.
    static unsafe (Quad Quad, int Sides, double Score) Refine(Quad quad, Mat image, double reach)
    {
        const int samples = 64;
        int range = (int)Math.Round(reach), width = image.Width, height = image.Height;
        var random = new Random(7); // fester Startwert: gleiches Bild, gleiches Ergebnis
        var lines = new (Point2d A, Point2d B)[4];
        int supported = 0;
        double total = 0;
        byte* data = image.DataPointer;
        long stride = image.Step();
        var profile = new double[2 * range + 7, 3];
        var valid = new bool[2 * range + 7];
        var edge = new double[2 * range + 1];

        for (int side = 0; side < 4; side++)
        {
            Point2d a = quad.Corners[side], b = quad.Corners[(side + 1) % 4], span = b - a;
            var along = span * (1 / a.DistanceTo(b));
            var outward = new Point2d(along.Y, -along.X);
            var peaks = new List<(double Offset, double Strength)>[samples];

            for (int s = 0; s < samples; s++)
            {
                var start0 = a + span * (0.04 + 0.92 * s / (samples - 1));
                for (int i = 0; i < valid.Length; i++)
                {
                    double c0 = 0, c1 = 0, c2 = 0;
                    valid[i] = true;
                    for (int t = -7; t <= 7; t += 2)
                    {
                        double x = start0.X + outward.X * (i - range - 3) + along.X * t, y = start0.Y + outward.Y * (i - range - 3) + along.Y * t;
                        if (x < 0 || y < 0 || x >= width || y >= height) { valid[i] = false; break; }
                        byte* p = data + (long)y * stride + (long)x * 3;
                        c0 += p[0]; c1 += p[1]; c2 += p[2];
                    }
                    (profile[i, 0], profile[i, 1], profile[i, 2]) = (c0 / 8, c1 / 8, c2 / 8);
                }
                for (int i = 0; i < edge.Length; i++)
                {
                    edge[i] = 0;
                    if (!(valid[i] && valid[i + 1] && valid[i + 2] && valid[i + 4] && valid[i + 5] && valid[i + 6])) continue;
                    double strength = 0, sum = 0;
                    for (int c = 0; c < 3; c++)
                    {
                        double step = (profile[i, c] + profile[i + 1, c] + profile[i + 2, c] - profile[i + 4, c] - profile[i + 5, c] - profile[i + 6, c]) / 3;
                        strength += Math.Abs(step);
                        sum += step;
                    }
                    edge[i] = sum > 0 ? strength : 0.6 * strength; // Papier ist meist heller als der Tisch
                }
                var found = new List<(double Offset, double Strength)>();
                for (int i = 1; i < edge.Length - 1; i++)
                {
                    if (edge[i] <= 6 || edge[i] < edge[i - 1] || edge[i] <= edge[i + 1]) continue;
                    double bend = edge[i - 1] - 2 * edge[i] + edge[i + 1]; // Parabel: genauer als ein Pixel
                    found.Add((i - range + (bend == 0 ? 0 : 0.5 * (edge[i - 1] - edge[i + 1]) / bend), edge[i]));
                }
                peaks[s] = found.OrderByDescending(f => f.Strength).Take(5).ToList();
            }

            List<(double X, double Offset, double Strength)> Hits(double start, double slope)
            {
                var hits = new List<(double, double, double)>(samples);
                for (int s = 0; s < samples; s++)
                {
                    double x = s / (samples - 1.0), expected = start + slope * x, top = 0, offset = 0;
                    foreach (var p in peaks[s])
                        if (Math.Abs(p.Offset - expected) < 2 && p.Strength > top) (top, offset) = (p.Strength, p.Offset);
                    if (top > 0) hits.Add((x, offset, top));
                }
                return hits;
            }

            (double Score, double Start, double Slope) best = (0, 0, 0);
            var usable = Enumerable.Range(0, samples).Where(s => peaks[s].Count > 0).ToArray();
            if (usable.Length > samples / 4)
                for (int n = 0; n < 300; n++)
                {
                    int i = usable[random.Next(usable.Length)], j = usable[random.Next(usable.Length)];
                    if (Math.Abs(i - j) <= samples / 5) continue;
                    double p = peaks[i][random.Next(peaks[i].Count)].Offset, q = peaks[j][random.Next(peaks[j].Count)].Offset;
                    double slope0 = (q - p) / (j - i) * (samples - 1), start1 = p - slope0 * i / (samples - 1);
                    if (Math.Abs(start1) >= reach || Math.Abs(start1 + slope0) >= reach) continue;
                    double score = Hits(start1, slope0).Sum(x => 0.5 + Math.Min(x.Strength, 90) / 90) * (1 - 0.3 * Math.Abs(start1 + slope0 / 2) / reach);
                    if (score > best.Score) best = (score, start1, slope0);
                }
            double start = best.Start, slope = best.Slope;
            var hit = Hits(start, slope);
            total += best.Score / samples;
            if (hit.Count >= samples * 2 / 5)
            {
                supported++;
                double mx = hit.Average(p => p.X), mo = hit.Average(p => p.Offset), xx = hit.Sum(p => (p.X - mx) * (p.X - mx));
                if (xx > 0) { slope = hit.Sum(p => (p.X - mx) * (p.Offset - mo)) / xx; start = mo - slope * mx; }
            }
            else (start, slope) = (0, 0);
            lines[side] = (a + span * 0.04 + outward * start, a + span * 0.96 + outward * (start + slope));
        }

        var corners = new Point2d[4];
        for (int i = 0; i < 4; i++)
        {
            var (p, p2) = lines[(i + 3) % 4];
            var (q, q2) = lines[i];
            Point2d u = p2 - p, v = q2 - q;
            double denominator = Quad.Cross(u, v);
            var corner = Math.Abs(denominator) < 1e-6 ? quad.Corners[i] : p + u * (Quad.Cross(q - p, v) / denominator);
            corners[i] = corner.DistanceTo(quad.Corners[i]) < 3 * reach ? corner : quad.Corners[i];
        }
        return (new Quad(corners), supported, total);
    }

    /// Wahres Seitenverhältnis (Breite/Höhe) trotz Perspektive, nach Zhang & He „Whiteboard scanning“.
    static double TrueAspect(Quad quad, double width, double height)
    {
        Vec3d V(Point2d p) => new(p.X - width / 2, p.Y - height / 2, 1);
        Vec3d Cross(Vec3d a, Vec3d b) => new(a.Item1 * b.Item2 - a.Item2 * b.Item1, a.Item2 * b.Item0 - a.Item0 * b.Item2, a.Item0 * b.Item1 - a.Item1 * b.Item0);
        double Dot(Vec3d a, Vec3d b) => a.Item0 * b.Item0 + a.Item1 * b.Item1 + a.Item2 * b.Item2;
        Vec3d m1 = V(quad.Corners[0]), m2 = V(quad.Corners[1]), m4 = V(quad.Corners[2]), m3 = V(quad.Corners[3]);
        var n2 = m2 * (Dot(Cross(m1, m4), m3) / Dot(Cross(m2, m4), m3)) - m1;
        var n3 = m3 * (Dot(Cross(m1, m4), m2) / Dot(Cross(m3, m4), m2)) - m1;
        double side = Math.Max(width, height), f2 = -(n2.Item0 * n3.Item0 + n2.Item1 * n3.Item1) / (n2.Item2 * n3.Item2);
        // Fast frontal ist die Brennweite nicht bestimmbar, dann gilt ein üblicher Webcam-Wert.
        if (!double.IsFinite(f2) || f2 < 0.36 * side * side || f2 > 4 * side * side) f2 = 0.81 * side * side;
        double Length(Vec3d n) => (n.Item0 * n.Item0 + n.Item1 * n.Item1) / f2 + n.Item2 * n.Item2;
        return Math.Sqrt(Length(n2) / Length(n3));
    }

    /// Entzerrt das Blatt. Was nahe an A4 liegt, wird genau A4. Dpi ist die echte Auflösung des Fotos.
    public static (Mat Image, bool IsA4, int Dpi) Flatten(Mat photo, Quad quad)
    {
        var c = quad.Corners;
        double aspect = TrueAspect(quad, photo.Width, photo.Height);
        bool isA4 = NearA4(aspect);
        if (isA4) aspect = aspect > 1 ? A4 : 1 / A4;
        // Mindestens 200 dpi (A4), damit kleine Schrift für die Texterkennung groß genug ist.
        double longSide = Math.Clamp(Enumerable.Range(0, 4).Max(i => c[i].DistanceTo(c[(i + 1) % 4])), 2339, 4677);
        var size = aspect > 1 ? new Size(longSide, longSide / aspect) : new Size(longSide * aspect, longSide);
        var center = (c[0] + c[1] + c[2] + c[3]) * 0.25;
        // Hauchdünn nach innen, sonst bleibt ein Tischrand.
        var from = c.Select(p => center + (p - center) * 0.996).Select(p => new Point2f((float)p.X, (float)p.Y)).ToArray();
        Point2f[] to = [new(0, 0), new(size.Width, 0), new(size.Width, size.Height), new(0, size.Height)];
        using var transform = Cv2.GetPerspectiveTransform(from, to);
        var flat = new Mat();
        Cv2.WarpPerspective(photo, flat, transform, size, InterpolationFlags.Cubic, BorderTypes.Replicate);
        double dpi = Math.Sqrt(quad.Area / ((double)size.Width * size.Height)) * Math.Max(size.Width, size.Height) / 11.69;
        return (flat, isA4, (int)dpi);
    }

    /// Schatten und Farbstich entfernen: jeder Bereich wird durch seine Papierhelligkeit geteilt, Farben bleiben.
    public static Mat Clean(Mat page)
    {
        using var paper = new Mat();
        Cv2.Resize(page, paper, new Size(), 0.125, 0.125, InterpolationFlags.Area);
        using var kernel = Cv2.GetStructuringElement(MorphShapes.Ellipse, new Size(21, 21));
        Cv2.Dilate(paper, paper, kernel);
        Cv2.GaussianBlur(paper, paper, new Size(0, 0), 12);
        Cv2.Max(paper, new Scalar(149, 149, 149), paper); // große dunkle Flächen (Fotos, Balken) sollen dunkel bleiben
        Cv2.Resize(paper, paper, page.Size(), 0, 0, InterpolationFlags.Linear);
        using var ratio = new Mat();
        Cv2.Divide(page, paper, ratio, 1.053 * 255); // Papier ganz weiß
        using var curve = new Mat(1, 256, MatType.CV_8UC1);
        for (int i = 0; i < 256; i++) curve.Set(0, i, (byte)Math.Round(255 * Math.Pow(i / 255.0, 1.7))); // blasse Tinte kräftiger
        Cv2.LUT(ratio, curve, ratio);
        using var soft = new Mat();
        Cv2.GaussianBlur(ratio, soft, new Size(0, 0), 2);
        var sharp = new Mat();
        Cv2.AddWeighted(ratio, 1.4, soft, -0.4, 0, sharp);
        return sharp;
    }

    /// Restschräge des Drucks in Grad: der Winkel, bei dem die Textzeilen am klarsten getrennt sind.
    static unsafe double Skew(Mat page)
    {
        using var gray = new Mat();
        Cv2.CvtColor(page, gray, ColorConversionCodes.BGR2GRAY);
        double scale = 900.0 / Math.Max(page.Width, page.Height);
        Cv2.Resize(gray, gray, new Size(), scale, scale, InterpolationFlags.Area);
        int w = gray.Width, h = gray.Height;
        var ink = new List<(double X, double Y, double Weight)>();
        for (int y = h / 20; y < h * 19 / 20; y++)
        {
            byte* row = gray.DataPointer + y * gray.Step();
            for (int x = w / 20; x < w * 19 / 20; x++)
                if (row[x] < 200) ink.Add((x - w / 2, y, 200 - row[x]));
        }
        if (ink.Count <= 300) return 0;
        double Sharpness(double degrees)
        {
            double slope = Math.Tan(degrees * Math.PI / 180), sum = 0;
            var rows = new double[h + 200];
            foreach (var p in ink)
            {
                double y = p.Y - p.X * slope + 100;
                int i = (int)y;
                if (i < 0 || i + 1 >= rows.Length) continue;
                rows[i] += p.Weight * (1 - (y - i));
                rows[i + 1] += p.Weight * (y - i);
            }
            for (int i = 1; i < rows.Length; i++) sum += (rows[i] - rows[i - 1]) * (rows[i] - rows[i - 1]);
            return sum;
        }
        double coarse = Enumerable.Range(-16, 33).Select(i => i * 0.25).MaxBy(Sharpness);
        double fine = Enumerable.Range(-5, 11).Select(i => coarse + i * 0.05).MaxBy(Sharpness);
        // Nur drehen, wenn klar besser als gerade; sonst (Foto, Skizze) nichts verändern.
        return Math.Abs(fine) < 4 && Sharpness(fine) > 1.05 * Sharpness(0) ? fine : 0;
    }

    public static Mat Straighten(Mat page)
    {
        double angle = Skew(page);
        if (angle == 0) return page.Clone();
        using var rotation = Cv2.GetRotationMatrix2D(new Point2f(page.Width / 2f, page.Height / 2f), angle, 1);
        var result = new Mat();
        Cv2.WarpAffine(page, result, rotation, page.Size(), InterpolationFlags.Cubic, BorderTypes.Replicate);
        return result;
    }
}
