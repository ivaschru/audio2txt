using System.ComponentModel;

namespace Audio2TXT;

// Для чтения, копирования и экспорта строим одни и те же интервалы.
// В библиотеке и протоколе синхронизации остаётся исходный документ.
internal sealed class ReadingParagraph(string speaker, Cue segment) : INotifyPropertyChanged
{
    public string Speaker { get; } = speaker;
    public Cue Segment { get; } = segment;
    public string Text => Segment.Text;

    // Подсветка принадлежит строке представления. При повторном создании
    // контейнера WPF увидит актуальное состояние, даже если реплика звучала
    // вне экрана. В документ, экспорт и синхронизацию этот признак не попадает.
    public event PropertyChangedEventHandler? PropertyChanged;
    public bool IsPlaying { get; private set; }
    public void SetPlaying(bool value)
    {
        IsPlaying = value;
        PropertyChanged?.Invoke(this, new(nameof(IsPlaying)));
    }

    public static ReadingParagraph? PlayingAt(ReadingParagraph[] rows, double milliseconds) =>
        Array.FindLast(rows, row => row.Segment.Start <= milliseconds && milliseconds < row.Segment.End);

    public static IEnumerable<ReadingParagraph> From(Transcript document, bool edited = false) =>
        Segments(document, edited).Select(cue => new ReadingParagraph(document.SpeakerName(cue), cue));

    public static IEnumerable<Cue> Segments(Transcript document, bool edited)
    {
        // После сохранения в редакторе границы считаются авторскими.
        if (edited)
        {
            foreach (var cue in document.Cues) yield return cue;
            yield break;
        }
        var cues = document.Cues;
        // В справочнике старой записи могут оставаться неиспользуемые имена.
        // Считаем только говорящих, которые встречаются в самих репликах.
        var singleSpeaker = cues.Select(c => c.Speaker).Where(id => !string.IsNullOrWhiteSpace(id))
            .Distinct().Take(2).Count() == 1;
        int first = 0;
        while (first < cues.Count)
        {
            int next = first + 1;
            while (next < cues.Count)
            {
                if (Continues(cues[next - 1], cues[next])) next++;
                else if (singleSpeaker && next + 1 < cues.Count &&
                    JoinsPhrase(cues[next - 1], cues[next], cues[next + 1])) next += 2;
                else break;
            }

            var group = cues.GetRange(first, next - first);
            // При наложениях последний фрагмент может закончиться раньше
            // предыдущего. Для субтитров нужен конец всего интервала.
            yield return group[0] with
            {
                End = group.Max(cue => cue.End),
                Text = string.Join(" ", group.Select(cue => cue.Text.Trim()))
            };
            first = next;
        }
    }

    // Короткий предлог порой остаётся без голоса посреди одной фразы.
    // Проверяем всю паузу между известными фрагментами и отсутствие
    // наложения на предлог. Его собственную метку в документе не меняем.
    private static bool JoinsPhrase(Cue left, Cue middle, Cue right) =>
        string.IsNullOrWhiteSpace(middle.Speaker) && left.End <= middle.Start && middle.End <= right.Start &&
        Continues(left, right) && middle.Text.Trim().ToLowerInvariant() is
            "в" or "во" or "к" or "ко" or "с" or "со" or "у" or "о" or "об" or "из" or "на" or "по" or
            "за" or "от" or "до" or "для" or "под" or "при" or "без" or "про" or "над" or "через";

    private static bool Continues(Cue previous, Cue next)
    {
        // Сопоставляем идентификаторы. Одинаковые подписи и два неизвестных
        // голоса сами по себе не подтверждают, что человек продолжил говорить.
        if (string.IsNullOrWhiteSpace(previous.Speaker) || previous.Speaker != next.Speaker ||
            next.Start - previous.End > 3000) return false;

        // Учитываем знак конца фразы внутри кавычек или скобок.
        var tail = previous.Text.AsSpan().TrimEnd().TrimEnd("»”’\"')]").TrimEnd();
        return tail.IsEmpty || tail[^1] is not ('.' or '!' or '?' or '…');
    }
}
