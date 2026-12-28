using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using FlashCap;
using PixelFormats = System.Windows.Media.PixelFormats;

namespace WebcamScanner;

public partial class MainWindow : Window
{
    readonly Scanner scanner;
    readonly Camera camera = new();
    IReadOnlyList<Page> shown = [];
    bool canClose;

    public MainWindow(Scanner scanner)
    {
        InitializeComponent();
        this.scanner = scanner;
        OpenFolder.ToolTip = scanner.Folder;
        scanner.Changed += Refresh;
        scanner.Live += ShowLive;
        Refresh();
    }

    public async void StartDevices()
    {
        camera.Frame += scanner.OnFrame;
        RefreshCameras();
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) }; // Kamera ein- oder ausgesteckt
        timer.Tick += (_, _) => RefreshCameras();
        timer.Start();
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
        if (devices.Select(d => d.Identity).SequenceEqual(Cameras.Items.Cast<CaptureDeviceDescriptor>().Select(d => d.Identity)))
        {
            if (devices.Count == 0) Hint.Text = "Keine Kamera gefunden";
            return;
        }
        var current = (Cameras.SelectedItem as CaptureDeviceDescriptor)?.Identity;
        Cameras.ItemsSource = devices;
        Cameras.SelectedItem = devices.FirstOrDefault(d => d.Identity.Equals(current)) ?? devices.FirstOrDefault();
    }

    async void OnCamera(object sender, SelectionChangedEventArgs e)
    {
        try { await camera.Use(Cameras.SelectedItem as CaptureDeviceDescriptor); }
        catch (Exception error) { Hint.Text = "Kamera nicht verfügbar, nutzt sie ein anderes Programm? " + error.Message; }
    }

    void ShowLive(LiveSheet live)
    {
        Video.Source = BitmapSource.Create(live.Width, live.Height, 96, 96, PixelFormats.Bgr24, null, live.Pixels, live.Width * 3);
        var color = !live.Steady ? Colors.Gold : live.Certain ? Colors.LimeGreen : Colors.DarkOrange;
        Outline.Points = new PointCollection(live.Quad?.Scaled(live.Width, live.Height).Corners.Select(p => new Point(p.X, p.Y)) ?? []);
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
