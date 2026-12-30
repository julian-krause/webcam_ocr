using System.IO;
using OpenCvSharp;
using PdfSharp.Drawing;
using PdfSharp.Fonts;
using PdfSharp.Pdf;
using PdfSharp.UniversalAccessibility;
using Tesseract;

namespace WebcamScanner;

public record Line(string Text, double X, double Y, double Width, double Height, double Confidence); // Lage in Anteilen der Seite

public record Page(byte[] Jpeg, int Width, int Height, bool IsA4, int Dpi, double Confidence, bool Certain, bool Whole, List<Line> Lines)
{
    /// Gemessen: darunter wird 8-Punkt-Schrift lückenhaft gelesen, darüber vollständig.
    public const int MinimumDpi = 120;

    /// Was der Nutzer prüfen sollte, bevor das Papier weggelegt wird.
    public string? Warning =>
        Whole ? "Blatt nicht erkannt, ganzes Foto gespeichert"
        : !Certain ? "Blattkante unsicher, dunklere Unterlage verwenden"
        : Lines.Count == 0 ? "kein Text erkannt"
        : Confidence < 0.7 ? "Text schlecht lesbar, bitte prüfen"
        : Dpi < MinimumDpi ? $"nur {Dpi} dpi, kleine Schrift evtl. unlesbar"
        : null;

    /// quad = null: kein Blatt gefunden, dann wird das ganze Foto unverändert zur Seite. Eine Aufnahme geht nie verloren.
    public static Page Make(Mat photo, Quad? quad, bool certain)
    {
        var (raw, isA4, dpi) = quad is null ? (photo.Clone(), false, 0) : Document.Flatten(photo, quad);
        using var _ = raw;
        using var flat = quad is null ? raw.Clone() : Document.Clean(raw);
        // Quer oder kopfüber liegende Blätter: die Drehung mit dem am besten lesbaren Text gewinnt.
        var turns = new RotateFlags?[] { null, RotateFlags.Rotate90Clockwise, RotateFlags.Rotate180, RotateFlags.Rotate90Counterclockwise };
        var tries = turns.AsParallel().AsOrdered().WithDegreeOfParallelism(4).Select(turn =>
        {
            using var turned = new Mat();
            if (turn is { } t) Cv2.Rotate(flat, turned, t); else flat.CopyTo(turned);
            var image = quad is null ? turned.Clone() : Document.Straighten(turned);
            var lines = Read(image);
            return (Image: image, Lines: lines, Score: lines.Where(l => l.Confidence > 0.5).Sum(l => l.Confidence * l.Text.Length));
        }).ToList();
        var best = tries.MaxBy(t => t.Score);
        Cv2.ImEncode(".jpg", best.Image, out var jpeg, new ImageEncodingParam(ImwriteFlags.JpegQuality, 90));
        var page = new Page(jpeg, best.Image.Width, best.Image.Height, isA4, dpi,
            best.Lines.Sum(l => l.Confidence * l.Text.Length) / Math.Max(1, best.Lines.Sum(l => l.Text.Length)), certain, quad is null, best.Lines);
        foreach (var t in tries) t.Image.Dispose();
        return page;
    }

    static List<Line> Read(Mat image)
    {
        // Relativer Pfad: Tesseract und Vosk scheitern sonst an Umlauten im Ordnernamen.
        using var engine = new TesseractEngine("models", "deu", EngineMode.LstmOnly);
        engine.SetVariable("user_defined_dpi", "200");
        engine.SetVariable("debug_file", "NUL");
        Cv2.ImEncode(".bmp", image, out var bytes);
        using var pix = Pix.LoadFromMemory(bytes);
        using var page = engine.Process(pix, PageSegMode.Auto);
        using var iterator = page.GetIterator();
        var lines = new List<Line>();
        iterator.Begin();
        do
        {
            string text = iterator.GetText(PageIteratorLevel.TextLine)?.Trim() ?? "";
            double confidence = iterator.GetConfidence(PageIteratorLevel.TextLine) / 100;
            if (text == "" || confidence < 0.3 || !iterator.TryGetBoundingBox(PageIteratorLevel.TextLine, out var box)) continue;
            lines.Add(new Line(text, box.X1 / (double)image.Width, box.Y1 / (double)image.Height,
                box.Width / (double)image.Width, box.Height / (double)image.Height, confidence));
        } while (iterator.Next(PageIteratorLevel.TextLine));
        return lines;
    }

    public static byte[] Pdf(IEnumerable<Page> pages)
    {
        GlobalFontSettings.UseWindowsFontsUnderWindows = true;
        using var pdf = new PdfDocument();
        pdf.SetPdfA();
        pdf.Info.Title = "Scan";
        pdf.Language = "de-DE";
        var structure = UAManager.ForDocument(pdf).StructureBuilder; // PDF/A verlangt, dass jeder Inhalt gekennzeichnet ist
        foreach (var page in pages)
        {
            var sheet = pdf.AddPage();
            double scale = 841.89 / Math.Max(page.Width, page.Height); // lange Seite = A4
            sheet.Width = XUnit.FromPoint(page.Width * scale);
            sheet.Height = XUnit.FromPoint(page.Height * scale);
            using var canvas = XGraphics.FromPdfPage(sheet);
            // Text zuerst, das Bild deckt ihn zu: unsichtbar, aber durchsuchbar und kopierbar.
            foreach (var line in page.Lines)
            {
                var font = new XFont("Arial", Math.Max(1, line.Height * sheet.Height.Point * 0.8));
                double width = canvas.MeasureString(line.Text, font).Width;
                if (width <= 0) continue;
                var state = canvas.Save();
                canvas.TranslateTransform(line.X * sheet.Width.Point, (line.Y + line.Height * 0.8) * sheet.Height.Point);
                canvas.ScaleTransform(line.Width * sheet.Width.Point / width, 1);
                structure.BeginElement(PdfBlockLevelElementTag.Paragraph);
                canvas.DrawString(line.Text, font, XBrushes.Black, 0, 0);
                structure.End();
                canvas.Restore(state);
            }
            using var image = XImage.FromStream(new MemoryStream(page.Jpeg));
            structure.BeginElement(PdfIllustrationElementTag.Figure, "Gescannte Seite", new XRect(0, 0, sheet.Width.Point, sheet.Height.Point));
            canvas.DrawImage(image, 0, 0, sheet.Width.Point, sheet.Height.Point);
            structure.End();
        }
        using var stream = new MemoryStream();
        pdf.Save(stream);
        return stream.ToArray();
    }
}
