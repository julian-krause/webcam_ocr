using System.Globalization;
using System.IO;
using System.Text;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using OpenCvSharp;

namespace WebcamScanner;

/// Webcam-Scanner.exe --selftest <testdata> <ausgabe>: gleiche Testfotos wie Selftest.swift, dazu Sprache, PDF und Oberfläche.
static class Selftest
{
    const string Letter = "Rechtsanwälte Muster & Partner Aktenzeichen: 12 O 345/26 Sehr geehrte Damen und Herren, in der vorbezeichneten Angelegenheit "
        + "zeigen wir an, dass wir die rechtlichen Interessen der Klägerin vertreten. Eine auf uns lautende Vollmacht ist beigefügt. Wir fordern Sie auf, "
        + "den offenen Betrag in Höhe von 4.711,50 Euro bis zum 15.01.2027 auf das unten genannte Konto zu überweisen. Nach fruchtlosem Ablauf der Frist "
        + "werden wir ohne weitere Ankündigung gerichtliche Schritte einleiten. Mit freundlichen Grüßen";

    public static async Task<int> Run(string data, string output)
    {
        Directory.CreateDirectory(output);
        var log = new StringBuilder();
        var failures = new List<string>();
        try
        {
            await Task.Run(() => Scenes(data, output, log, failures));
            Speech(data, log, failures);
            await Window(data, output, log, failures);
        }
        catch (Exception e) { failures.Add(e.ToString()); }
        log.AppendLine(failures.Count == 0 ? "Selbsttest OK" : "FEHLER:\n" + string.Join("\n", failures));
        System.IO.File.WriteAllText(Path.Combine(output, "ergebnis.txt"), log.ToString());
        return failures.Count == 0 ? 0 : 1;
    }

    static void Scenes(string data, string output, StringBuilder log, List<string> failures)
    {
        log.AppendLine("Szene                    Ecken   Wörter   dpi  Sicherheit  Suche ms  Seite ms");
        var pages = new List<Page>();
        int n = 0;
        foreach (var row in System.IO.File.ReadAllLines(Path.Combine(data, "truth.txt")))
        {
            var fields = row.Split(';');
            string name = fields[0];
            var v = fields.Skip(1).Select(f => double.Parse(f, CultureInfo.InvariantCulture)).ToArray();
            var truth = new Quad(Enumerable.Range(0, 4).Select(i => new Point2d(v[2 * i], v[2 * i + 1])).ToArray());
            using var photo = Cv2.ImRead(Path.Combine(data, $"{n++}.jpg"));
            try
            {
                var clock = System.Diagnostics.Stopwatch.StartNew();
                var (quad, certain) = Document.Locate(photo);
                long search = clock.ElapsedMilliseconds;
                var page = Page.Make(photo, quad, certain);
                pages.Add(page);
                double error = Enumerable.Range(0, 4).Min(r => new Quad(Enumerable.Range(0, 4).Select(i => quad.Corners[(i + r) % 4]).ToArray())
                    .MaxDistance(truth)) / Math.Max(photo.Width, photo.Height) * 100;
                var read = page.Lines.SelectMany(l => l.Text.Split(' ')).ToHashSet();
                var words = Letter.Split(' ');
                double share = words.Count(read.Contains) / (double)words.Length;
                bool hand = name == "Handschrift kopfüber", invisible = name == "Hell ohne Schatten";
                log.AppendLine($"{name,-24} {error,5:F2}%  {share,5:P0}  {page.Dpi,4}  {page.Confidence,5:F2}       {search,5}     {clock.ElapsedMilliseconds - search,5}{(certain ? "" : "  unsicher")}");
                // Zwei gleiche Blätter ohne Kontrast dazwischen sind nicht trennbar, dort zählt nur der Text.
                if (error > (invisible ? 6 : 0.2) && name != "Zweites Blatt darunter") failures.Add(name + ": Ecken");
                if (certain == invisible) failures.Add(name + ": Sicherheit falsch eingeschätzt");
                if (share < (hand ? 0.3 : 0.85)) failures.Add(name + ": Text");
                if (page.Lines.Count == 0 || page.Lines.Min(l => l.Y) > 0.3) failures.Add(name + ": Drehung");
                if (!page.IsA4) failures.Add(name + ": nicht A4");
            }
            catch (ScanException e) { failures.Add($"{name}: {e.Message}"); }
        }
        using var first = Cv2.ImRead(Path.Combine(data, "0.jpg"));
        using var cut = new Mat(first, new Rect(0, 0, first.Width, first.Height * 3 / 4));
        using var empty = new Mat(first.Size(), MatType.CV_8UC3, new Scalar(50, 80, 115));
        foreach (var (name, image) in new[] { ("Angeschnittenes Blatt", cut), ("Leerer Tisch", empty) })
            try { Document.Locate(image); failures.Add(name + " nicht abgelehnt"); }
            catch (ScanException e) { log.AppendLine($"{name}: {e.Message}"); }
        var whole = Page.Make(cut, null, false);
        if (!whole.Whole || whole.Warning is null) failures.Add("Ganzes Foto ohne Blatterkennung");
        pages.Add(whole);
        System.IO.File.WriteAllBytes(Path.Combine(output, "alle.pdf"), Page.Pdf(pages));
    }

    static void Speech(string data, StringBuilder log, List<string> failures)
    {
        Command? heard = null;
        var voice = new Voice();
        voice.Spoken += c => heard = c;
        foreach (var (file, expected) in new (string, Command?)[] { ("aufnehmen", Command.Capture), ("foto", Command.Capture),
                     ("neu", Command.NewDocument), ("loeschen", Command.DeleteLast), ("reden", null) })
        {
            heard = null;
            foreach (var chunk in System.IO.File.ReadAllBytes(Path.Combine(data, file + ".wav")).Skip(44).Chunk(3200)) voice.Feed(chunk, chunk.Length);
            log.AppendLine($"Sprache {file}: {heard?.ToString() ?? "nichts"}");
            if (heard != expected) failures.Add("Sprache: " + file);
        }
        if (Voice.Parse("aufnehmen neues dokument") != Command.Capture) failures.Add("Befehlsreihenfolge");
    }

    /// Echtes Fenster mit Testfotos statt Kamera: aufnehmen, löschen, neues Dokument.
    static async Task Window(string data, string output, StringBuilder log, List<string> failures)
    {
        string folder = Path.Combine(output, "Scans");
        var scanner = new Scanner(folder);
        var window = new MainWindow(scanner);
        window.Show();
        byte[] photo = System.IO.File.ReadAllBytes(Path.Combine(data, "1.jpg"));
        using var camera = new Timer(_ => scanner.OnFrame(() => photo), null, 0, 100);

        async Task Do(Command command)
        {
            await Task.Delay(2500); // Rahmen einschwingen lassen
            scanner.Run(command);
            await scanner.Idle();
            log.AppendLine("Oberfläche: " + scanner.Status);
        }
        await Do(Command.Capture);
        photo = System.IO.File.ReadAllBytes(Path.Combine(data, "10.jpg"));
        await Do(Command.Capture);
        await Do(Command.Capture);
        await Do(Command.DeleteLast);
        if (scanner.Pages.Count != 2) failures.Add($"Oberfläche: {scanner.Pages.Count} statt 2 Seiten");
        await Task.Delay(1000);
        Screenshot(window, Path.Combine(output, "fenster.png"));
        await Do(Command.NewDocument);
        if (scanner.Pages.Count != 0 || Directory.GetFiles(folder).Length != 1) failures.Add("Oberfläche: Dokument nicht sauber abgeschlossen");
    }

    static void Screenshot(System.Windows.Window window, string path)
    {
        var content = (System.Windows.FrameworkElement)window.Content;
        var visual = new DrawingVisual();
        using (var context = visual.RenderOpen())
        {
            context.DrawRectangle(Brushes.White, null, new System.Windows.Rect(0, 0, content.ActualWidth, content.ActualHeight));
            context.DrawRectangle(new VisualBrush(content), null, new System.Windows.Rect(0, 0, content.ActualWidth, content.ActualHeight));
        }
        var bitmap = new RenderTargetBitmap((int)content.ActualWidth, (int)content.ActualHeight, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(visual);
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(bitmap));
        using var file = System.IO.File.Create(path);
        encoder.Save(file);
    }
}
