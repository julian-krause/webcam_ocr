using System.IO;
using System.Windows;

namespace Fotokamera;

public partial class App : Application
{
    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        Directory.SetCurrentDirectory(AppContext.BaseDirectory); // Sprachmodell wird relativ geladen
        DispatcherUnhandledException += (_, error) =>
        {
            MessageBox.Show(error.Exception.Message, "Fotokamera");
            error.Handled = true;
        };
        new MainWindow().Show();
    }
}
