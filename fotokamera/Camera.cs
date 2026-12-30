using FlashCap;

namespace Fotokamera;

/// Eine Kamera, wie sie in der Auswahl steht. Windows meldet sie oft doppelt (Media Foundation und DirectShow), bestes Angebot zuerst.
/// shortcut: zwei baugleiche Kameras mit gleichem Namen erscheinen als eine, trennen, falls jemand so etwas anschließt.
public sealed record CameraChoice(string Name, List<CaptureDeviceDescriptor> Sources);

/// Liefert die Bilder so, wie die Kamera sie schickt (JPEG), sonst als BMP. Auf einem Hintergrund-Thread, abrufbar nur während des Ereignisses.
public sealed class Camera
{
    public event Action<Func<byte[]>> Frame = _ => { };
    /// Was tatsächlich eingestellt ist, für die Anzeige.
    public string Format { get; private set; } = "";
    CaptureDevice? device;

    public static List<CameraChoice> Devices => new CaptureDevices().EnumerateDescriptors()
        .Where(d => d.DeviceType is DeviceTypes.DirectShow or DeviceTypes.MediaFoundation && Best(d) is not null)
        .GroupBy(d => d.Name)
        .Select(g => new CameraChoice(g.Key, g.OrderByDescending(d => Pixels(Best(d)!))
            .ThenByDescending(d => d.DeviceType == DeviceTypes.MediaFoundation).ToList())).ToList();

    static int Pixels(VideoCharacteristics c) => c.Width * c.Height;

    /// Höchste Auflösung zuerst. Mehr als 30 Bilder/s bringen nichts und werden stärker komprimiert.
    static VideoCharacteristics? Best(CaptureDeviceDescriptor device) => device.Characteristics
        .Where(c => c.PixelFormat != PixelFormats.Unknown && (double)c.FramesPerSecond >= 5)
        .OrderByDescending(Pixels).ThenByDescending(c => c.PixelFormat == PixelFormats.JPEG).ThenBy(c => (double)c.FramesPerSecond > 31)
        .ThenByDescending(c => (double)c.FramesPerSecond).FirstOrDefault();

    public async Task Use(CameraChoice? choice)
    {
        if (device is { } old)
        {
            device = null;
            await old.StopAsync();
            await old.DisposeAsync();
        }
        foreach (var source in choice?.Sources ?? [])
        {
            var format = Best(source)!;
            CaptureDevice? opened = null;
            try
            {
                opened = await source.OpenAsync(format, scope => Frame(scope.Buffer.CopyImage));
                await opened.StartAsync();
                device = opened;
                Format = $"{format.PixelFormat}, {source.DeviceType}, eingestellt {format.Width} × {format.Height}";
                return;
            }
            catch (Exception) when (source != choice!.Sources[^1]) // nächster Weg zur selben Kamera
            {
                if (opened is not null) await opened.DisposeAsync();
            }
        }
    }
}
