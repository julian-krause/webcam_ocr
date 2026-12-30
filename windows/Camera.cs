using FlashCap;

namespace WebcamScanner;

/// Liefert Bilder als JPEG- oder BMP-Bytes, auf einem Hintergrund-Thread. Abrufbar nur während des Ereignisses.
public sealed class Camera
{
    public event Action<Func<byte[]>> Frame = _ => { };
    CaptureDevice? device;

    public static List<CaptureDeviceDescriptor> Devices => new CaptureDevices().EnumerateDescriptors()
        .Where(d => d.DeviceType == DeviceTypes.DirectShow && Best(d) is not null).ToList();

    /// Format, in dem ein A4-Blatt die meisten Pixel bekommt. Unter 5 Bildern/s wäre der Live-Rahmen unbrauchbar.
    static VideoCharacteristics? Best(CaptureDeviceDescriptor device) => device.Characteristics
        .Where(c => c.PixelFormat != PixelFormats.Unknown && (double)c.FramesPerSecond >= 5)
        .OrderByDescending(c => Math.Max(Math.Min(c.Height, c.Width * 297.0 / 210), Math.Min(c.Width, c.Height * 297.0 / 210)))
        .ThenByDescending(c => (double)c.FramesPerSecond).FirstOrDefault();

    public async Task Use(CaptureDeviceDescriptor? descriptor)
    {
        if (device is { } old)
        {
            device = null;
            await old.StopAsync();
            await old.DisposeAsync();
        }
        if (descriptor is null || Best(descriptor) is not { } format) return;
        device = await descriptor.OpenAsync(format, scope => Frame(scope.Buffer.CopyImage));
        await device.StartAsync();
    }
}
