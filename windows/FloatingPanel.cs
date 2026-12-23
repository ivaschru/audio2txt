using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using Forms = System.Windows.Forms;

namespace Audio2TXT;

/// <summary>
/// Перемещение панели записи и заголовка диктовки. От курсора до
/// рабочей области всё измеряем в физических пикселях Win32. Координаты
/// WPF в DIP на двух мониторах с разным масштабом нельзя вычитать напрямую.
/// </summary>
internal sealed class FloatingPanel
{
    private readonly Window window;
    private readonly Func<(string? Screen, int Right, int Top)> read;
    private System.Drawing.Point? drag;

    internal FloatingPanel(Window window, FrameworkElement surface,
        Func<(string? Screen, int Right, int Top)> read, Action<string, int, int> save)
    {
        this.window = window;
        this.read = read;
        surface.Cursor = Cursors.SizeAll;
        // Обычные события WPF всплывают только для свободной поверхности.
        // Button сам обрабатывает нажатие и захват мыши до родителя.
        surface.MouseLeftButtonDown += (_, e) =>
        {
            GetWindowRect(Handle, out var rect);
            var point = Forms.Cursor.Position;
            if (!surface.CaptureMouse()) return;
            drag = new(point.X - rect.Left, point.Y - rect.Top);
            e.Handled = true;
        };
        surface.MouseMove += (_, _) =>
        {
            if (drag is not { } offset) return;
            var point = Forms.Cursor.Position;
            Move(point.X - offset.X, point.Y - offset.Y);
        };
        surface.MouseLeftButtonUp += (_, _) =>
        {
            if (drag is null) return;
            drag = null;
            surface.ReleaseMouseCapture();
            var screen = Forms.Screen.FromPoint(Forms.Cursor.Position);
            GetWindowRect(Handle, out var rect);
            save(screen.DeviceName, screen.WorkingArea.Right - rect.Right, rect.Top - screen.WorkingArea.Top);
            Position();
        };
        surface.LostMouseCapture += (_, _) => drag = null;
    }

    private IntPtr Handle => new WindowInteropHelper(window).Handle;

    internal void Position()
    {
        // Смена содержимого во время жеста не должна вырывать окно из-под мыши.
        if (drag is not null) return;
        var saved = read();
        var screen = Forms.Screen.AllScreens.FirstOrDefault(s => s.DeviceName == saved.Screen);
        var area = (screen ?? Forms.Screen.FromPoint(Forms.Cursor.Position)).WorkingArea;
        GetWindowRect(Handle, out var rect);
        var point = Origin(area, rect.Right - rect.Left, rect.Bottom - rect.Top,
            screen is null ? 12 : saved.Right, screen is null ? 12 : saved.Top);
        Move(point.X, point.Y);
    }

    // Сохраняем привязку к правому верхнему углу и после изменения
    // разрешения. При отключении монитора исходные настройки не затираем.
    internal static System.Drawing.Point Origin(System.Drawing.Rectangle area, int width, int height, int right, int top)
    {
        int lastX = area.Right - width, lastY = area.Bottom - height;
        return new(Math.Max(area.Left, Math.Min(lastX, lastX - right)),
            Math.Max(area.Top, Math.Min(lastY, area.Top + top)));
    }

    // Переносим без изменения размера, порядка окон и фокуса ввода.
    private void Move(int left, int top) =>
        SetWindowPos(Handle, IntPtr.Zero, left, top, 0, 0, 0x0001 | 0x0004 | 0x0010);

    [StructLayout(LayoutKind.Sequential)] private struct Bounds { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window, out Bounds bounds);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr window, IntPtr other, int x, int y, int width, int height, int flags);
}
