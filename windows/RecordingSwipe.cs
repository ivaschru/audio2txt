namespace Audio2TXT;

// Величины в логических пикселях WPF. Выбираем ось по первому заметному
// смещению, чтобы снос пальца в конце прокрутки не открывал корзину.
internal sealed class RecordingSwipe(double width)
{
    public double Width => width;
    public bool Horizontal { get; private set; }
    public bool Vertical { get; private set; }
    public double Offset { get; private set; }

    public void Move(double dx, double dy)
    {
        if (Vertical) return;
        if (!Horizontal)
        {
            if (Math.Max(Math.Abs(dx), Math.Abs(dy)) < 10) return;
            if (Math.Abs(dx) <= Math.Abs(dy)) { Vertical = true; return; }
            Horizontal = true;
        }
        // Даже свайп до самого края только раскрывает действие. При
        // движении пальца обратно кнопка уезжает вместе с текстом строки.
        Offset = Math.Clamp(dx, -width, 0);
    }

    public bool Reveal => Horizontal && Offset <= -width / 2;
}
