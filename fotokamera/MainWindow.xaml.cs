using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Fotokamera;

public partial class MainWindow : Window
{
    readonly Photos photos = new(Photos.DefaultFolder);
    readonly Camera camera = new();
    int count, frames, drawing;
    string size = "noch keins";

    public MainWindow() => InitializeComponent();

    async void OnLoaded(object sender, RoutedEventArgs e)
    {
        camera.Frame += photos.OnFrame;
        camera.Frame += Preview;
        camera.Frame += _ => Interlocked.Increment(ref frames);
        RefreshCameras();
        // Kamera ein- oder ausgesteckt: Windows meldet WM_DEVICECHANGE.
        var plugged = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.5) };
        plugged.Tick += (_, _) => { plugged.Stop(); RefreshCameras(); };
        ((HwndSource)PresentationSource.FromVisual(this)!).AddHook((IntPtr _, int message, IntPtr _, IntPtr _, ref bool _) =>
        {
            if (message == 0x0219) { plugged.Stop(); plugged.Start(); }
            return IntPtr.Zero;
        });
        var counter = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        counter.Tick += (_, _) => Source.Text = $"Kamerabild {size}, {Interlocked.Exchange(ref frames, 0)} Bilder/s ({camera.Format})";
        counter.Start();
        try
        {
            var voice = await Task.Run(() => new Voice());
            voice.Heard += text => Dispatcher.BeginInvoke(() => Heard.Text = text);
            voice.Shoot += () => Dispatcher.BeginInvoke(Shoot);
            voice.Start();
        }
        catch (Exception error) { Heard.Text = "Sprache aus: " + error.Message; }
    }

    void RefreshCameras()
    {
        if (Cameras.IsDropDownOpen) return;
        var devices = Camera.Devices;
        if (devices.Count == 0) Status.Text = "Keine Kamera gefunden";
        if (devices.Select(d => d.Name).SequenceEqual(Cameras.Items.Cast<CameraChoice>().Select(d => d.Name))) return;
        string? current = (Cameras.SelectedItem as CameraChoice)?.Name;
        Cameras.ItemsSource = devices;
        // Die Insta360 selbst bevorzugen, nicht ihre virtuelle Kamera.
        Cameras.SelectedItem = devices.FirstOrDefault(d => d.Name == current)
            ?? devices.FirstOrDefault(d => d.Name.Contains("Insta360") && !d.Name.Contains("Virtual")) ?? devices.FirstOrDefault();
    }

    async void OnCamera(object sender, SelectionChangedEventArgs e)
    {
        try
        {
            await camera.Use(Cameras.SelectedItem as CameraChoice);
            if (Cameras.SelectedItem is not null) Status.Text = "Bereit";
        }
        catch (Exception error) { Status.Text = "Kamera nicht verfügbar, nutzt sie ein anderes Programm? " + error.Message; }
    }

    /// Nur die Vorschau ist verkleinert (etwa 15 Bilder/s), die Fotos nicht.
    void Preview(Func<byte[]> image)
    {
        if (Interlocked.Exchange(ref drawing, 1) == 1) return;
        byte[] bytes;
        try { bytes = image(); }
        catch { drawing = 0; throw; }
        Task.Run(async () =>
        {
            try
            {
                var pause = Task.Delay(65);
                var full = BitmapFrame.Create(new MemoryStream(bytes), BitmapCreateOptions.DelayCreation, BitmapCacheOption.None);
                string now = $"{full.PixelWidth} × {full.PixelHeight}";
                var picture = new BitmapImage();
                picture.BeginInit();
                picture.DecodePixelWidth = 1280;
                picture.CacheOption = BitmapCacheOption.OnLoad;
                picture.StreamSource = new MemoryStream(bytes);
                picture.EndInit();
                picture.Freeze();
                await Dispatcher.InvokeAsync(() => { Video.Source = picture; size = now; });
                await pause;
            }
            catch (Exception) { } // einzelnes kaputtes Bild auslassen
            finally { drawing = 0; }
        });
    }

    async void Shoot()
    {
        try
        {
            string path = await photos.Take();
            Status.Text = $"Foto {++count} gespeichert: {Path.GetFileName(path)} ({new FileInfo(path).Length / 1e6:F1} MB)";
            Beep(1200, 80);
        }
        catch (Exception error)
        {
            Status.Text = "NICHT gespeichert: " + error.Message;
            Beep(300, 400);
        }
    }

    static void Beep(int frequency, int milliseconds) => Task.Run(() =>
    {
        try { Console.Beep(frequency, milliseconds); } catch { /* kein Tonausgang */ }
    });

    void OnShoot(object sender, RoutedEventArgs e) => Shoot();

    void OnKey(object sender, KeyEventArgs e)
    {
        if (e.Key != Key.Space || Cameras.IsDropDownOpen) return;
        e.Handled = true;
        if (!e.IsRepeat) Shoot();
    }

    void OnOpenFolder(object sender, RoutedEventArgs e)
    {
        Directory.CreateDirectory(photos.Folder);
        Process.Start(new ProcessStartInfo(photos.Folder) { UseShellExecute = true });
    }
}
