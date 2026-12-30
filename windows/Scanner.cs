using System.IO;
using System.Threading.Channels;
using OpenCvSharp;

namespace WebcamScanner;

/// Verkleinertes Livebild (BGR, nur während des Ereignisses gültig) und die echte Größe des Kamerabilds.
public record LivePicture(byte[] Pixels, int Width, int Height, int FullWidth, int FullHeight);

/// Was die Blattsuche gerade findet. Ecken in Anteilen des Bildes (0...1).
public record LiveSheet(Quad? Quad, bool Good, bool Steady, string Hint);

/// Ablauf: Live-Erkennung, Aufnahme, Dokument. Alles außer OnFrame läuft auf dem Oberflächen-Thread.
/// Ein Dokument = eine PDF-Datei. Sie wird nach jeder Seite neu geschrieben, ein Absturz kostet also nichts.
public sealed class Scanner(string folder)
{
    public event Action Changed = () => { };
    public event Action<LiveSheet> Live = _ => { };
    public event Action<LivePicture> Picture = _ => { };
    public string Folder => folder;
    public string Status { get; private set; } = "Bereit";
    public IReadOnlyList<Page> Pages { get; private set; } = [];
    public string? File { get; private set; }

    readonly SynchronizationContext ui = SynchronizationContext.Current!;
    Task commands = Task.CompletedTask;   // auslösen, nacheinander
    Task processing = Task.CompletedTask; // speichern, nacheinander; blockiert das Auslösen nicht
    List<Quad> history = [];
    int misses, busy, showing;
    bool large;
    byte[] pixels = [];
    volatile bool steady;
    volatile Channel<byte[]>? wanted;

    /// Dokumente-Ordner, aber nie in OneDrive: Mandantenunterlagen sollen nicht unbemerkt in die Cloud.
    public static string DefaultFolder
    {
        get
        {
            string documents = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
            bool cloud = documents.Contains("OneDrive", StringComparison.OrdinalIgnoreCase);
            return Path.Combine(cloud ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) : documents, "Scans");
        }
    }

    /// image wandelt das Kamerabild erst um, wenn es gebraucht wird: bei 4K kostet das sonst dauernd Rechenzeit.
    public void OnFrame(Func<byte[]> image)
    {
        var channel = wanted;
        bool show = Interlocked.Exchange(ref showing, 1) == 0;
        if (channel is null && !show) return; // voriges Bild wird noch angezeigt
        byte[] bytes;
        try { bytes = image(); }
        catch { if (show) showing = 0; throw; }
        channel?.Writer.TryWrite(bytes);
        if (show) Task.Run(() => Show(bytes));
    }

    /// Livebild mit bis zu 15 Bildern/s. Die Blattsuche läuft daneben und bremst es nicht.
    async Task Show(byte[] bytes)
    {
        try
        {
            var pause = Task.Delay(65);
            // 4K gleich in halber Größe dekodieren, das ist viel schneller und reicht für Anzeige und Suche.
            using var decoded = Cv2.ImDecode(bytes, large ? ImreadModes.ReducedColor2 : ImreadModes.Color);
            if (decoded.Empty()) return;
            var full = large ? new Size(decoded.Width * 2, decoded.Height * 2) : decoded.Size();
            large = full.Width >= 2560;
            double scale = Math.Min(1, 1600.0 / Math.Max(decoded.Width, decoded.Height));
            var image = new Mat();
            Cv2.Resize(decoded, image, new Size(), scale, scale, InterpolationFlags.Area);
            int width = image.Width, height = image.Height;
            if (pixels.Length != width * height * 3) pixels = new byte[width * height * 3];
            System.Runtime.InteropServices.Marshal.Copy(image.Data, pixels, 0, pixels.Length);
            if (Interlocked.Exchange(ref busy, 1) == 0) _ = Task.Run(() => Search(image, (double)width / full.Width));
            else image.Dispose();
            var drawn = new TaskCompletionSource();
            ui.Post(_ => { try { Picture(new LivePicture(pixels, width, height, full.Width, full.Height)); } finally { drawn.SetResult(); } }, null);
            await Task.WhenAll(drawn.Task, pause);
        }
        finally { showing = 0; }
    }

    async Task Search(Mat image, double scale)
    {
        try
        {
            var clock = System.Diagnostics.Stopwatch.StartNew();
            using (image)
            {
                var live = Track(image, scale);
                ui.Post(_ => Live(live), null);
            }
            await Task.Delay((int)clock.ElapsedMilliseconds * 2); // höchstens ein Drittel der Zeit rechnen, der PC bleibt benutzbar
        }
        finally { busy = 0; }
    }

    LiveSheet Track(Mat image, double scale)
    {
        Quad? shown = null;
        bool good = false; // Kanten sicher und genug Auflösung
        string hint;
        try
        {
            var found = Document.Locate(image);
            var quad = found.Quad.Scaled(1.0 / image.Width, 1.0 / image.Height);
            // Sprung = Blatt bewegt oder gewechselt, dann neu anfangen statt zu mitteln.
            if (history.Count > 0 && history[^1].MaxDistance(quad) > 0.008) history = [];
            history = [.. history.TakeLast(4), quad];
            misses = 0;
            shown = new Quad(Enumerable.Range(0, 4).Select(i =>
                history.Aggregate(new Point2d(), (sum, q) => sum + q.Corners[i]) * (1.0 / history.Count)).ToArray());
            int dpi = (int)(Math.Sqrt(found.Quad.Area / (8.27 * 11.69)) / scale); // angenommen A4
            good = found.Certain && dpi >= Page.MinimumDpi;
            steady = history.Count >= 3;
            hint = !steady ? "Ruhig halten" : !found.Certain ? "Kante unsicher: „Aufnehmen“ speichert das ganze Bild"
                : good ? $"Bereit ({dpi} dpi): „Aufnehmen“ sagen"
                : found.Quad.LiesAcross(image.Width, image.Height) ? $"Nur {dpi} dpi: Blatt um 90° drehen"
                : $"Nur {dpi} dpi: näher heran oder bessere Kamera wählen";
        }
        catch (ScanException e)
        {
            steady = false;
            hint = e.Message;
            // Einzelner Aussetzer lässt den Rahmen nicht flackern.
            if (++misses < 3 && history.Count > 0) (shown, hint) = (history[^1], "Ruhig halten");
            else (history, hint) = ([], e.Message + ": „Aufnehmen“ speichert das ganze Bild");
        }
        return new LiveSheet(shown, good, steady, hint);
    }

    public void Run(Command command)
    {
        commands = After(commands, async () =>
        {
            switch (command)
            {
                case Command.Capture: await Capture(); break;
                case Command.NewDocument: Process(() => { Finish(); return Task.CompletedTask; }); break;
                case Command.DeleteLast: Process(() => Delete(Pages.LastOrDefault())); break;
            }
        });
    }

    public void Remove(Page page) => Process(() => Delete(page));

    /// Vor dem Beenden laufende Aufnahmen zu Ende speichern.
    public async Task Idle()
    {
        await commands;
        await processing;
    }

    void Process(Func<Task> work) => processing = After(processing, work);

    async Task After(Task previous, Func<Task> work)
    {
        await previous;
        try { await work(); }
        catch (Exception e)
        {
            Say(e is IOException && File is not null ? $"Nicht gespeichert, ist das PDF noch geöffnet? {e.Message}" : e.Message);
            Beep((300, 350));
        }
    }

    void Say(string status)
    {
        Status = status;
        Changed();
    }

    static void Beep(params (int Frequency, int Milliseconds)[] tones) => Task.Run(() =>
    {
        try { foreach (var (f, ms) in tones) Console.Beep(f, ms); } catch { /* kein Tonausgang */ }
    });

    async Task Capture()
    {
        Say("Nehme auf …");
        // Kurz warten, bis das Blatt ruhig liegt, sonst verwackelt das Foto.
        for (int i = 0; i < 40 && !steady && history.Count > 0; i++) await Task.Delay(50);
        var photos = await NextFrames(3);
        var (photo, quad) = await Task.Run(() =>
        {
            var sharpest = photos.Select(b => Cv2.ImDecode(b, ImreadModes.Color)).OrderByDescending(Sharpness).ToList();
            foreach (var other in sharpest.Skip(1)) other.Dispose();
            try
            {
                var found = Document.Locate(sharpest[0]);
                return (sharpest[0], found.Certain ? found.Quad : null); // unsicher: lieber alles behalten als falsch zuschneiden
            }
            catch (ScanException) { return (sharpest[0], (Quad?)null); } // ganzes Foto speichern
        });
        Beep((1200, 70)); // Foto im Kasten, ab hier darf umgeblättert werden
        Say("Speichere …");
        Process(async () =>
        {
            using (photo)
            {
                var page = await Task.Run(() => Page.Make(photo, quad));
                await Store([.. Pages, page]);
                Say($"Seite {Pages.Count} gespeichert (Foto {photo.Width} × {photo.Height}" + (page.Whole ? ")" : $", {page.Dpi} dpi)") + (page.Warning is { } w ? $", aber: {w}" : ""));
                if (page.Warning is not null) Beep((600, 120), (450, 180));
            }
        });
    }

    async Task<List<byte[]>> NextFrames(int count)
    {
        var channel = Channel.CreateUnbounded<byte[]>();
        wanted = channel;
        try
        {
            using var timeout = new CancellationTokenSource(3000);
            var frames = new List<byte[]>();
            while (frames.Count < count) frames.Add(await channel.Reader.ReadAsync(timeout.Token));
            return frames;
        }
        catch (OperationCanceledException) { throw new ScanException("Keine Kamera aktiv"); }
        finally { wanted = null; }
    }

    static double Sharpness(Mat photo)
    {
        using var gray = new Mat();
        Cv2.CvtColor(photo, gray, ColorConversionCodes.BGR2GRAY);
        using var edges = new Mat();
        Cv2.Laplacian(gray, edges, MatType.CV_32F);
        Cv2.MeanStdDev(edges, out _, out var deviation);
        return deviation.Val0;
    }

    /// Schreibt erst die Datei und übernimmt die Seiten danach, damit Anzeige und Datei nie auseinanderlaufen.
    async Task Store(List<Page> pages)
    {
        if (pages.Count == 0)
        {
            if (File is not null) System.IO.File.Delete(File); // nur die eigene, jetzt leere Datei
            (File, Pages) = (null, []);
            return;
        }
        Directory.CreateDirectory(folder);
        string path = File ?? Path.Combine(folder, $"Scan {DateTime.Now:yyyy-MM-dd HH.mm.ss}.pdf");
        bool isNew = File is null;
        await Task.Run(() =>
        {
            // Erst daneben schreiben, dann tauschen: nie eine halbe PDF.
            System.IO.File.WriteAllBytes(path + ".tmp", Page.Pdf(pages));
            System.IO.File.Move(path + ".tmp", path, overwrite: !isNew);
        });
        (File, Pages) = (path, pages);
    }

    void Finish()
    {
        if (File is null) throw new ScanException("Noch keine Seite aufgenommen");
        string done = $"Fertig: {Path.GetFileName(File)}, {Pages.Count} Seite(n)";
        (File, Pages) = (null, []);
        Say(done);
        Beep((900, 90), (1400, 140));
    }

    async Task Delete(Page? page)
    {
        int index = Pages.ToList().IndexOf(page!);
        if (page is null || index < 0) throw new ScanException("Keine Seite zum Löschen");
        await Store(Pages.Where(p => p != page).ToList());
        Say($"Seite {index + 1} gelöscht");
        Beep((700, 80));
    }
}
