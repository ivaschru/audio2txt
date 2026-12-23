using System.Diagnostics;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;
using NAudio.CoreAudioApi;
using NAudio.CoreAudioApi.Interfaces;
using Forms = System.Windows.Forms;

namespace Audio2TXT;

internal static class Corner
{
    internal static void Place(Window window)
    {
        // Screen coordinates are pixels and WPF positions use DIPs. Convert
        // using the window's current transform before placing the overlay.
        var area = Forms.Screen.FromPoint(Forms.Cursor.Position).WorkingArea;
        var source = PresentationSource.FromVisual(window);
        var point = source?.CompositionTarget?.TransformFromDevice.Transform(new Point(area.Right, area.Top))
            ?? new Point(area.Right, area.Top);
        window.Top = point.Y + 14;
        window.Left = point.X - window.Width - 14;
    }
}

internal sealed class CaptureWindow : Window
{
    private readonly FloatingPanel position;
    private readonly AudioCapture capture;
    private readonly TextBlock time = new() { FontSize = 30, FontWeight = FontWeights.SemiBold };
    private readonly TextBlock microphoneText = new(), systemText = new();
    private readonly ProgressBar microphone = new() { Maximum = 1, Height = 6 };
    private readonly ProgressBar system = new() { Maximum = 1, Height = 6 };
    private readonly Button stopButton = new() { Content = "Стоп", Margin = new Thickness(0) };
    private readonly Border meters = new() { CornerRadius = new CornerRadius(12), Padding = new Thickness(12),
        Margin = new Thickness(0, 12, 0, 0) };
    private readonly ProgressBar saving = new() { Maximum = 100, Height = 7, Visibility = Visibility.Collapsed,
        Margin = new Thickness(0, 12, 0, 0) };
    private long nextDb;
    private bool allowClose;

    internal CaptureWindow(AudioCapture capture, Action stop, Settings settings, Action saveSettings)
    {
        this.capture = capture;
        Style = (Style)Application.Current.FindResource(typeof(Window));
        Title = "Запись Audio2TXT";
        Width = 336;
        WindowStyle = WindowStyle.None;
        SizeToContent = SizeToContent.Height;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        ShowActivated = false;
        Topmost = true;
        var panel = new StackPanel { Margin = new Thickness(16) };
        var controls = new DockPanel();
        DockPanel.SetDock(stopButton, Dock.Right);
        stopButton.Style = (Style)Application.Current.FindResource("Primary");
        controls.Children.Add(stopButton);
        var grip = new TextBlock { Text = "⠿", FontSize = 22, Margin = new Thickness(0, 0, 8, 0),
            VerticalAlignment = VerticalAlignment.Center, ToolTip = "Перетащите панель записи" };
        grip.SetResourceReference(TextBlock.ForegroundProperty, "Secondary");
        controls.Children.Add(grip);
        controls.Children.Add(time);
        stopButton.Click += (_, _) => stop();
        panel.Children.Add(controls);
        // Скрытая панель по-прежнему доступна из трея, в том числе
        // при сведении дорожек. Не вызываем stop при сворачивании.
        var hide = new Button { Content = "Скрыть", Margin = new Thickness(0, 12, 0, 0),
            ToolTip = "Запись продолжится. Вернуть панель можно в главном окне или в трее." };
        hide.Click += (_, _) => Hide();
        var levels = new StackPanel();
        levels.Children.Add(microphoneText); levels.Children.Add(microphone);
        levels.Children.Add(systemText); levels.Children.Add(system);
        microphone.Margin = new Thickness(0, 5, 0, 12);
        system.Margin = new Thickness(0, 5, 0, 3);
        meters.SetResourceReference(Border.BackgroundProperty, "Panel");
        foreach (var meter in new[] { microphone, system, saving })
        {
            meter.SetResourceReference(ProgressBar.ForegroundProperty, "Accent");
            meter.SetResourceReference(ProgressBar.BackgroundProperty, "Edge");
        }
        meters.Child = levels;
        panel.Children.Add(meters);
        panel.Children.Add(saving);
        panel.Children.Add(hide);
        AutomationProperties.SetName(microphone, "Уровень микрофона");
        AutomationProperties.SetName(system, "Уровень системного звука");
        AutomationProperties.SetName(saving, "Сохранение записи");
        var frame = new Border { Child = panel, BorderThickness = new Thickness(1) };
        frame.SetResourceReference(Border.BorderBrushProperty, "Edge");
        frame.SetResourceReference(Border.BackgroundProperty, "Paper");
        Content = frame;
        position = new FloatingPanel(this, frame,
            () => (settings.CaptureScreen, settings.CaptureRight, settings.CaptureTop),
            (screen, right, top) =>
            {
                (settings.CaptureScreen, settings.CaptureRight, settings.CaptureTop) = (screen, right, top);
                saveSettings();
            });
        Closing += (_, e) => { if (!allowClose) { e.Cancel = true; Hide(); } };
    }

    internal void ShowPanel()
    {
        // После Show у окна уже есть HWND и итоговый размер. При возврате
        // из трея монитор или его рабочая область могли измениться.
        Show();
        UpdateLayout();
        position.Position();
    }

    internal void UpdateLevels(string elapsed)
    {
        time.Text = elapsed;
        microphone.Value = capture.MicrophoneLevel;
        system.Value = capture.SystemLevel;
        // Bars follow the 200 ms clock; the numbers change only twice a
        // second, independently of refresh jitter in the dispatcher.
        long now = Environment.TickCount64;
        if (now < nextDb) return;
        nextDb = (now / 500 + 1) * 500;
        microphoneText.Text = $"Микрофон · {Decibels(microphone.Value)}";
        systemText.Text = $"Звук Windows · {Decibels(system.Value)}";
    }

    internal void Saving(string elapsed, int percent)
    {
        time.Text = elapsed;
        Title = "Сохранение записи";
        stopButton.Content = $"{percent}%";
        AutomationProperties.SetName(stopButton, $"Сохранение записи · {percent}%");
        stopButton.IsEnabled = false;
        meters.Visibility = Visibility.Collapsed;
        saving.Visibility = Visibility.Visible;
        saving.Value = percent;
    }

    private static string Decibels(double level) => level > 0 ? $"{20 * Math.Log10(level):0} дБ" : "−∞ дБ";
    internal void ForceClose() { allowClose = true; Close(); }
}

internal sealed class MeetingDetector : IDisposable
{
    private static readonly HashSet<string> MeetingApps = new(StringComparer.OrdinalIgnoreCase)
    {
        "Teams", "ms-teams", "Zoom", "Zoom Workplace", "chrome", "msedge", "firefox",
        "browser", "Telemost", "Telegram", "Discord", "Slack", "Webex", "Skype"
    };
    private readonly Settings settings;
    private readonly Func<bool> blocked;
    private readonly Action record;
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromSeconds(1) };
    private DateTimeOffset detected, shown;
    private string? continuous;
    private bool offered;
    private Window? notice;

    public MeetingDetector(Settings settings, Func<bool> blocked, Action record)
    {
        this.settings = settings;
        this.blocked = blocked;
        this.record = record;
        timer.Tick += (_, _) => Tick();
        timer.Start();
    }

    private void Tick()
    {
        if (!settings.MeetingDetection || blocked()) { Close(); return; }
        string? active;
        try { active = ActiveMicrophoneSession(); }
        catch (System.Runtime.InteropServices.COMException) { return; }
        if (active is null)
        {
            continuous = null;
            offered = false;
            Close();
            return;
        }
        var now = DateTimeOffset.Now;
        if (continuous != active)
        {
            continuous = active;
            detected = now;
            offered = false;
            Close();
        }
        if (!offered && now - detected >= TimeSpan.FromSeconds(4))
        {
            offered = true;
            shown = now;
            Offer(active);
        }
        if (notice is not null && now - shown >= TimeSpan.FromSeconds(30)) Close();
    }

    private static string? ActiveMicrophoneSession()
    {
        // Only a supported app's live input session can offer recording.
        // Reading the session state never opens the mic or starts capture.
        using var devices = new MMDeviceEnumerator();
        using var microphone = devices.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Communications);
        var sessions = microphone.AudioSessionManager.Sessions;
        for (int i = 0; i < sessions.Count; i++)
        {
            using var session = sessions[i];
            if (session.State != AudioSessionState.AudioSessionStateActive || session.GetProcessID == 0) continue;
            try
            {
                using var process = Process.GetProcessById((int)session.GetProcessID);
                if (MeetingApps.Contains(process.ProcessName)) return process.ProcessName;
            }
            catch (ArgumentException) { }
        }
        return null;
    }

    private void Offer(string app)
    {
        var panel = new StackPanel { Margin = new Thickness(14) };
        panel.Children.Add(new TextBlock { Text = "Похоже, началась встреча", FontWeight = FontWeights.SemiBold });
        panel.Children.Add(new TextBlock { Text = app, Margin = new Thickness(0, 2, 0, 10) });
        var start = new Button { Content = "Начать запись", Style = (Style)Application.Current.FindResource("Primary") };
        var skip = new Button { Content = "Пропустить" };
        start.Click += (_, _) => { Close(); record(); };
        skip.Click += (_, _) => Close();
        panel.Children.Add(new WrapPanel { Children = { start, skip } });
        notice = new Window { Style = (Style)Application.Current.FindResource(typeof(Window)), Title = "Audio2TXT · Встреча", Content = panel, Width = 320, SizeToContent = SizeToContent.Height,
            Topmost = true, ShowActivated = false, ShowInTaskbar = false, ResizeMode = ResizeMode.NoResize };
        notice.SourceInitialized += (_, _) => { if (notice is not null) Corner.Place(notice); };
        notice.Closed += (_, _) => notice = null;
        notice.Show();
    }
    private void Close() => notice?.Close();
    public void Dispose() { timer.Stop(); Close(); }
}
