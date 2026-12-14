namespace Audio2TXT;

// Пока захвачен бегунок, ползунок и надпись времени принадлежат пользователю.
// Нативный декодер получает только конечную позицию после отпускания.
internal sealed class PlaybackSeek(Action pause, Action<TimeSpan> seek, Action play)
{
    private bool? resume;
    // MediaOpened может прийти уже после ухода со страницы. Отложенная
    // позиция относится только к текущей записи и сбрасывается вместе с ней.
    public TimeSpan? Pending { get; set; }
    public TimeSpan? TakePending()
    {
        var value = Pending;
        Pending = null;
        return value;
    }
    public bool Dragging => resume.HasValue;

    public void Begin(bool playing)
    {
        resume = playing;
        if (playing) pause();
    }

    public void Change(TimeSpan position)
    {
        // Стрелки клавиатуры и щелчок по шкале обходятся без DragCompleted.
        if (!Dragging) seek(position);
    }

    public void Finish(TimeSpan position, bool canceled)
    {
        if (resume is not bool wasPlaying) return;
        resume = null;
        if (!canceled) seek(position);
        if (wasPlaying) play();
    }

    // Закрытие записи отменяет и отложенное возобновление воспроизведения.
    public void Reset()
    {
        Pending = null;
        resume = null;
    }
}
