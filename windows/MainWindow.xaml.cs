using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PixelFormats = System.Windows.Media.PixelFormats;

namespace WebcamScanner;

public partial class MainWindow : Window
{
    readonly Scanner scanner;
    readonly Camera camera = new();
    IReadOnlyList<Page> shown = [];
    bool canClose;
    int frames;
    string size = "noch keins";

    public MainWindow(Scanner scanner)
    {
        InitializeComponent();
        this.scanner = scanner;
        OpenFolder.ToolTip = scanner.Folder;
        scanner.Changed += Refresh;
        scanner.Live += ShowLive;
        scanner.Picture += ShowPicture;
        Refresh();
    }

    public async void StartDevices()
    {
        camera.Frame += scanner.OnFrame;
        RefreshCameras();
        // Kamera ein- oder ausgesteckt: Windows meldet WM_DEVICECHANGE. Ständiges Abfragen würde Bild und Oberfläche bremsen.
        var plugged = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.5) };
        plugged.Tick += (_, _) => { plugged.Stop(); RefreshCameras(); };
        ((HwndSource)PresentationSource.FromVisual(this)!).AddHook((IntPtr _, int message, IntPtr _, IntPtr _, ref bool _) =>
        {
            if (message == 0x0219) { plugged.Stop(); plugged.Start(); }
            return IntPtr.Zero;
        });
        camera.Frame += _ => Interlocked.Increment(ref frames);
        var counter = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        counter.Tick += (_, _) => Source.Text = $"Kamerabild {size}, {Interlocked.Exchange(ref frames, 0)} Bilder/s ({camera.Format})";
        counter.Start();
        try
        {
            var voice = await Task.Run(() => new Voice());
            voice.Heard += text => Dispatcher.BeginInvoke(() => Heard.Text = text);
            voice.Spoken += command => Dispatcher.BeginInvoke(() => scanner.Run(command));
            voice.Start();
        }
        catch (Exception e) { Heard.Text = "Sprache aus: " + e.Message; }
    }

    void RefreshCameras()
    {
        if (Cameras.IsDropDownOpen) return;
        var devices = Camera.Devices;
        if (devices.Select(d => d.Name).SequenceEqual(Cameras.Items.Cast<CameraChoice>().Select(d => d.Name)))
        {
            if (devices.Count == 0) Hint.Text = "Keine Kamera gefunden";
            return;
        }
        var current = (Cameras.SelectedItem as CameraChoice)?.Name;
        Cameras.ItemsSource = devices;
        Cameras.SelectedItem = devices.FirstOrDefault(d => d.Name == current) ?? devices.FirstOrDefault();
    }

    async void OnCamera(object sender, SelectionChangedEventArgs e)
    {
        try { await camera.Use(Cameras.SelectedItem as CameraChoice); }
        catch (Exception error) { Hint.Text = "Kamera nicht verfügbar, nutzt sie ein anderes Programm? " + error.Message; }
    }

    void ShowPicture(LivePicture picture)
    {
        Video.Source = BitmapSource.Create(picture.Width, picture.Height, 96, 96, PixelFormats.Bgr24, null, picture.Pixels, picture.Width * 3);
        size = $"{picture.FullWidth} × {picture.FullHeight}";
    }

    void ShowLive(LiveSheet live)
    {
        if (Video.Source is not { } video) return;
        var color = !live.Steady ? Colors.Gold : live.Good ? Colors.LimeGreen : Colors.DarkOrange;
        Outline.Points = new PointCollection(live.Quad?.Scaled(video.Width, video.Height).Corners.Select(p => new Point(p.X, p.Y)) ?? []);
        Outline.Stroke = new SolidColorBrush(color);
        Outline.Fill = new SolidColorBrush(color) { Opacity = 0.15 };
        Hint.Text = live.Hint;
    }

    void Refresh()
    {
        Status.Text = scanner.Status;
        if (ReferenceEquals(shown, scanner.Pages)) return;
        shown = scanner.Pages;
        PageList.Children.Clear();
        for (int i = 0; i < shown.Count; i++) PageList.Children.Add(Tile(shown[i], i + 1));
        PageScroll.ScrollToEnd();
    }

    UIElement Tile(Page page, int number)
    {
        var picture = new BitmapImage();
        picture.BeginInit();
        picture.DecodePixelWidth = 500;
        picture.CacheOption = BitmapCacheOption.OnLoad;
        picture.StreamSource = new MemoryStream(page.Jpeg);
        picture.EndInit();
        var image = new Image { Source = picture };
        AutomationProperties.SetName(image, $"Seite {number}");

        var delete = new Button { Content = "Löschen", Padding = new Thickness(8, 2, 8, 2) };
        AutomationProperties.SetName(delete, $"Seite {number} löschen");
        delete.Click += (_, _) => scanner.Remove(page);
        DockPanel.SetDock(delete, Dock.Right);
        var row = new DockPanel { Margin = new Thickness(0, 4, 0, 0) };
        row.Children.Add(delete);
        row.Children.Add(new TextBlock { Text = $"Seite {number}", VerticalAlignment = VerticalAlignment.Center });

        var tile = new StackPanel { Margin = new Thickness(0, 0, 0, 16) };
        tile.Children.Add(new Border { BorderBrush = Brushes.Silver, BorderThickness = new Thickness(1), Child = image });
        tile.Children.Add(row);
        if (page.Warning is { } warning)
            tile.Children.Add(new TextBlock { Text = "⚠ " + warning, Foreground = Brushes.Firebrick, FontSize = 12, TextWrapping = TextWrapping.Wrap });
        return tile;
    }

    void OnKey(object sender, KeyEventArgs e)
    {
        bool space = e.Key == Key.Space && !Cameras.IsDropDownOpen;
        if (!space && !(e.Key == Key.N && Keyboard.Modifiers == ModifierKeys.Control)) return;
        e.Handled = true;
        if (!e.IsRepeat) scanner.Run(space ? Command.Capture : Command.NewDocument);
    }

    void OnCapture(object sender, RoutedEventArgs e) => scanner.Run(Command.Capture);
    void OnNewDocument(object sender, RoutedEventArgs e) => scanner.Run(Command.NewDocument);

    void OnOpenFolder(object sender, RoutedEventArgs e)
    {
        Directory.CreateDirectory(scanner.Folder);
        Process.Start(new ProcessStartInfo(scanner.Folder) { UseShellExecute = true });
    }

    async void OnClosing(object? sender, CancelEventArgs e)
    {
        if (canClose) return;
        e.Cancel = true; // erst laufende Aufnahmen zu Ende speichern
        IsEnabled = false;
        await scanner.Idle();
        try { await camera.Use(null); } catch { /* Kamera schon weg */ }
        canClose = true;
        Close();
    }
}
