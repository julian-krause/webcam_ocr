using System.IO;
using OpenCvSharp;
using PdfSharp.Drawing;
using PdfSharp.Pdf;
using PdfSharp.UniversalAccessibility;

namespace WebcamScanner;

public record Page(byte[] Jpeg, int Width, int Height, bool IsA4, int Dpi, bool Whole)
{
    /// Gemessen: darunter wird 8-Punkt-Schrift lückenhaft gelesen, darüber vollständig.
    public const int MinimumDpi = 120;

    /// Was der Nutzer prüfen sollte, bevor das Papier weggelegt wird.
    public string? Warning =>
        Whole ? "Blatt nicht erkannt, ganzes Foto gespeichert"
        : Dpi < MinimumDpi ? $"nur {Dpi} dpi, kleine Schrift evtl. unlesbar"
        : null;

    /// quad = null: kein Blatt gefunden, dann wird das ganze Foto unverändert zur Seite. Eine Aufnahme geht nie verloren.
    public static Page Make(Mat photo, Quad? quad)
    {
        var (raw, isA4, dpi) = quad is null ? (photo.Clone(), false, 0) : Document.Flatten(photo, quad);
        using var flat = raw;
        Cv2.ImEncode(".jpg", flat, out var jpeg, new ImageEncodingParam(ImwriteFlags.JpegQuality, 95));
        return new Page(jpeg, flat.Width, flat.Height, isA4, dpi, quad is null);
    }

    public static byte[] Pdf(IEnumerable<Page> pages)
    {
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
