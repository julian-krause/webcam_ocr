using System.IO;
using System.Windows;

namespace WebcamScanner;

public partial class App : Application
{
    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        Directory.SetCurrentDirectory(AppContext.BaseDirectory); // Modelle werden relativ geladen
        if (e.Args is ["--selftest", var data, var output])
        {
            Shutdown(await Selftest.Run(data, output));
            return;
        }
        DispatcherUnhandledException += (_, error) =>
        {
            MessageBox.Show(error.Exception.Message, "Webcam-Scanner");
            error.Handled = true; // gespeicherte Seiten liegen schon auf der Platte, weiterarbeiten ist sicher
        };
        var window = new MainWindow(new Scanner(Scanner.DefaultFolder));
        window.Show();
        window.StartDevices();
    }
}
