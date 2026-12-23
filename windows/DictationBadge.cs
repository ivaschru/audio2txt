using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Threading;

namespace Audio2TXT;

/// <summary>
/// A movable status panel must not become the destination of dictation.
/// Use the Windows no-activate style for mouse clicks as well as Show().
/// Working areas and drag offsets use screen pixels for multi-monitor DPI.
/// </summary>
internal sealed class DictationBadge : Window
{
    private readonly FloatingPanel position;
    private readonly DispatcherTimer dismiss = new() { Interval = TimeSpan.FromSeconds(5) };
    private readonly TextBlock label = new() { TextWrapping = TextWrapping.Wrap, MaxWidth = 290, FontWeight = FontWeights.SemiBold };
    private readonly StackPanel buttons = new() { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 10, 0, 0) };
    private readonly TextBlock dot = new() { Text = "●", Margin = new Thickness(0, 0, 9, 0) };
    private readonly TextBlock duration = new() { Margin = new Thickness(10, 0, 0, 0) };
    private readonly StackPanel waveform = new() { Orientation = Orientation.Horizontal, Height = 38,
        HorizontalAlignment = HorizontalAlignment.Center };

    public DictationBadge(Settings settings, Action saveSettings)
    {
        Title = "Диктовка Audio2TXT";
        ShowActivated = false;
        ShowInTaskbar = false;
        Topmost = true;
        Focusable = false;
        WindowStyle = WindowStyle.None;
        ResizeMode = ResizeMode.NoResize;
        SizeToContent = SizeToContent.WidthAndHeight;
        AllowsTransparency = true;
        Background = System.Windows.Media.Brushes.Transparent;
        SetResourceReference(FontSizeProperty, "BodySize");
        SetResourceReference(ForegroundProperty, "Ink");
        dot.SetResourceReference(TextBlock.ForegroundProperty, "Accent");
        var heading = new DockPanel { Background = System.Windows.Media.Brushes.Transparent };
        heading.Children.Add(dot);
        DockPanel.SetDock(duration, Dock.Right);
        heading.Children.Add(duration);
        heading.Children.Add(label);
        // Меняем содержимое нижней строки без перемещения панели на
        // мониторе и без захвата фокуса у активного поля ввода.
        var body = new StackPanel { Width = 326 };
        body.Children.Add(heading);
        var lower = new Grid { MinHeight = 50 };
        for (int i = 0; i < DictationSignal.Columns; i++)
        {
            var bar = new Border { Width = 3, Height = 2, Margin = new Thickness(1, 0, 1, 0),
                CornerRadius = new CornerRadius(1.5), VerticalAlignment = VerticalAlignment.Center };
            bar.SetResourceReference(Border.BackgroundProperty, "Accent");
            waveform.Children.Add(bar);
        }
        lower.Children.Add(waveform);
        lower.Children.Add(buttons);
        body.Children.Add(lower);
        var frame = new Border { Child = body, BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14), Padding = new Thickness(16, 12, 16, 12) };
        frame.SetResourceReference(Border.BackgroundProperty, "Paper");
        frame.SetResourceReference(Border.BorderBrushProperty, "Edge");
        Content = frame;
        dismiss.Tick += (_, _) => { dismiss.Stop(); Hide(); };
        SourceInitialized += (_, _) =>
        {
            var handle = new WindowInteropHelper(this).Handle;
            const int exStyle = -20, noActivate = 0x08000000, toolWindow = 0x80;
            SetWindowLong(handle, exStyle, GetWindowLong(handle, exStyle) | noActivate | toolWindow);
        };
        position = new FloatingPanel(this, heading,
            () => (settings.BadgeScreen, settings.BadgeRight, settings.BadgeTop),
            (screen, right, top) =>
            {
                (settings.BadgeScreen, settings.BadgeRight, settings.BadgeTop) = (screen, right, top);
                saveSettings();
            });
        Closed += (_, _) => dismiss.Stop();
    }

    public void Display(string text, bool listening = false, Func<bool>? copy = null, bool transient = false)
    {
        dismiss.Stop();
        label.Text = text;
        waveform.Visibility = duration.Visibility = listening ? Visibility.Visible : Visibility.Collapsed;
        dot.Text = listening ? "●" : copy is not null ? "!" : "◌";
        buttons.Children.Clear();
        buttons.Visibility = copy is null ? Visibility.Collapsed : Visibility.Visible;
        if (copy is not null)
        {
            var recover = new Button { Content = "Скопировать", Focusable = false };
            var close = new Button { Content = "Закрыть", Focusable = false };
            recover.Click += (_, _) => { if (copy()) Hide(); };
            close.Click += (_, _) => Hide();
            buttons.Children.Add(recover);
            buttons.Children.Add(close);
        }
        if (!IsVisible) Show();
        UpdateLayout();
        position.Position();
        if (transient) dismiss.Start();
    }

    internal void UpdateSignal(DictationSignal source)
    {
        var (elapsed, levels) = source.Read();
        duration.Text = elapsed.TotalHours >= 1
            ? $"{(int)elapsed.TotalHours}:{elapsed.Minutes:00}:{elapsed.Seconds:00}"
            : $"{elapsed.Minutes:00}:{elapsed.Seconds:00}";
        for (int i = 0; i < levels.Length; i++)
        {
            // Отображаем мощность от –60 до 0 дБ. В тишине видна только
            // базовая линия. На шкалу не влияет частота таймера окна.
            double db = 10 * Math.Log10(Math.Max(1e-6, levels[i]));
            ((Border)waveform.Children[i]).Height = 2 + 34 * Math.Clamp((db + 60) / 60, 0, 1);
        }
    }

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")] private static extern int GetWindowLong(IntPtr window, int index);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongW")] private static extern int SetWindowLong(IntPtr window, int index, int value);
}
