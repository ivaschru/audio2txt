using System.Diagnostics;
using System.Windows;
using System.Windows.Media;
using Microsoft.Win32;

namespace Audio2TXT;

public partial class App : Application
{
    private Mutex? instance;

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        if (e.Args is ["--transcribe-local", var models, var input, var output, .. var flags])
        {
            // A WinExe does not own a console. Emit UTF-8 to the requested
            // output and use exit status for an unattended comparison.
            try
            {
                var document = await LocalEngine.TranscribeFileAsync(models, input, !flags.Contains("--no-speakers"));
                Library.Write(output, document);
                Shutdown(0);
            }
            catch (Exception ex) { File.WriteAllText(output + ".error.txt", ex.Message); Shutdown(1); }
            return;
        }
        // One process owns the JSON index, simultaneous audio capture and
        // the global shortcut. A second launch wakes the existing library.
        instance = new Mutex(true, "Local\\Audio2TXT.Library", out var owner);
        if (!owner && !e.Args.Contains("--self-test"))
        {
            using var wake = new EventWaitHandle(false, EventResetMode.AutoReset, "Local\\Audio2TXT.Show");
            wake.Set();
            Shutdown();
            return;
        }

        if (e.Args.Contains("--self-test"))
        {
            var report = e.Args.SkipWhile(x => x != "--self-test").Skip(1).FirstOrDefault();
            try
            {
                SelfTest.Run(report);
                // Только на выделенном рабочем столе CI. Создание настоящего
                // окна регистрирует горячую клавишу и значок в трее.
                if (owner && e.Args.Contains("--check-window"))
                {
                    Audio2TXT.MainWindow.CheckWindow();
                    if (report != null) File.AppendAllText(report, "\nПроверены окно WPF, обе темы, фильтр, правка, индикатор и отмена удаления.");
                }
                Shutdown(0);
            }
            catch (Exception ex) { if (report is not null) File.WriteAllText(report, ex.ToString()); Shutdown(1); }
            return;
        }

        var root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Audio2TXT");
        var library = new Library(root);
        Theme(library.Preferences);
        var window = new MainWindow(library);
        MainWindow = window;
        // Autostart only creates the tray icon. An explicit second launch
        // sends the existing process its normal Show event.
        if (!e.Args.Contains("--tray")) window.Show();
    }

    internal static void Theme(Settings settings)
    {
        var dark = settings.Theme == "Тёмная" || (settings.Theme == "Системная"
            && Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
                "AppsUseLightTheme", 1) is 0);
        Set("Ink", dark ? "#F2EFEB" : "#202623");
        Set("CloudReady", dark ? "#78DFA8" : "#156743");
        Set("Accent", dark ? "#FF9876" : "#A43D1D");
        Set("Paper", dark ? "#1C1C1E" : "#FCFAF7");
        Set("Panel", dark ? "#272629" : "#F2EEE8");
        Set("Edge", dark ? "#555052" : "#D9D3CA");
        Set("Secondary", dark ? "#C2BBB5" : "#605E59");
        Set("Selection", dark ? "#482D25" : "#F9DFD0");
        Current.Resources["HeadingSize"] = settings.TextSize * 1.5;
        Current.Resources["SmallSize"] = settings.TextSize * .83;
        Current.Resources["BodySize"] = (double)settings.TextSize;
    }

    private static void Set(string key, string hex) =>
        Current.Resources[key] = new SolidColorBrush((Color)ColorConverter.ConvertFromString(hex));
}
