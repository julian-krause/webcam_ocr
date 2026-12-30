using System.Collections.Concurrent;
using System.IO;

namespace Fotokamera;

/// Auslösen und speichern. Die Bytes der Kamera gehen unverändert in die Datei.
public sealed class Photos(string folder)
{
    readonly ConcurrentQueue<TaskCompletionSource<byte[]>> waiting = new();

    /// Bilder-Ordner, aber nie in OneDrive: Mandantenunterlagen sollen nicht unbemerkt in die Cloud.
    public static string DefaultFolder
    {
        get
        {
            string pictures = Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
            bool cloud = pictures.Contains("OneDrive", StringComparison.OrdinalIgnoreCase);
            return Path.Combine(cloud ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) : pictures, "Fotokamera");
        }
    }

    public string Folder => folder;

    /// Jedes „Aufnehmen“ bekommt das nächste Bild der Kamera.
    public void OnFrame(Func<byte[]> image)
    {
        if (waiting.TryDequeue(out var next)) next.TrySetResult(image());
    }

    /// Gibt den Pfad der gespeicherten Datei zurück.
    public async Task<string> Take()
    {
        var next = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        waiting.Enqueue(next);
        byte[] photo;
        try { photo = Complete(await next.Task.WaitAsync(TimeSpan.FromSeconds(3))); }
        catch (TimeoutException) { next.TrySetCanceled(); throw new IOException("Kein Bild von der Kamera"); }
        Directory.CreateDirectory(folder);
        string name = Path.Combine(folder, $"Foto {DateTime.Now:yyyy-MM-dd HH.mm.ss.fff}"), end = IsJpeg(photo) ? ".jpg" : ".bmp";
        for (int i = 1; ; i++)
        {
            string path = i == 1 ? name + end : $"{name} ({i}){end}";
            FileStream file;
            try { file = new FileStream(path, FileMode.CreateNew); } // überschreibt nie
            catch (IOException) when (File.Exists(path) && i < 100) { continue; }
            try { await using (file) await file.WriteAsync(photo); }
            catch { File.Delete(path); throw; } // Platte voll: keine halbe Datei liegen lassen
            return path;
        }
    }

    static bool IsJpeg(byte[] b) => b is [0xFF, 0xD8, ..];

    /// Manche Webcams lassen die Huffman-Tabellen weg, viele Programme können das JPEG dann nicht öffnen.
    /// Dann kommen die Standardtabellen dazu, die Bilddaten bleiben unberührt.
    public static byte[] Complete(byte[] photo)
    {
        if (!IsJpeg(photo)) return photo;
        for (int i = 2; i + 3 < photo.Length && photo[i] == 0xFF; i += 2 + (photo[i + 2] << 8 | photo[i + 3]))
        {
            if (photo[i + 1] == 0xC4) return photo;
            if (photo[i + 1] == 0xDA) return [.. photo[..i], .. StandardTables, .. photo[i..]];
        }
        return photo;
    }

    // ITU T.81, Anhang K.3
    static readonly byte[] StandardTables = Convert.FromHexString(
        "FFC4001F0000010501010101010100000000000000000102030405060708090A0BFFC400B5100002010303020403050504040000017D010203000411" +
        "05122131410613516107227114328191A1082342B1C11552D1F02433627282090A161718191A25262728292A3435363738393A434445464748494A53" +
        "5455565758595A636465666768696A737475767778797A838485868788898A92939495969798999AA2A3A4A5A6A7A8A9AAB2B3B4B5B6B7B8B9BAC2C3" +
        "C4C5C6C7C8C9CAD2D3D4D5D6D7D8D9DAE1E2E3E4E5E6E7E8E9EAF1F2F3F4F5F6F7F8F9FAFFC4001F0100030101010101010101010000000000000102" +
        "030405060708090A0BFFC400B51100020102040403040705040400010277000102031104052131061241510761711322328108144291A1B1C1092333" +
        "52F0156272D10A162434E125F11718191A262728292A35363738393A434445464748494A535455565758595A636465666768696A737475767778797A" +
        "82838485868788898A92939495969798999AA2A3A4A5A6A7A8A9AAB2B3B4B5B6B7B8B9BAC2C3C4C5C6C7C8C9CAD2D3D4D5D6D7D8D9DAE2E3E4E5E6E7" +
        "E8E9EAF2F3F4F5F6F7F8F9FA");
}
