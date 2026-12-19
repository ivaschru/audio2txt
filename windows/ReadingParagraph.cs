using System.ComponentModel;

namespace Audio2TXT;

// Для чтения, копирования и экспорта строим одни и те же интервалы.
// В библиотеке и протоколе синхронизации остаётся исходный документ.
internal sealed class ReadingParagraph(string speaker, Cue segment) : INotifyPropertyChanged
{
    public string Speaker { get; } = speaker;
    public Cue Segment { get; private set; } = segment;

    // Обновляем одну видимую строку без переустановки ItemsSource на каждый
    // символ. Выделение текста и позиция курсора остаются в поле редактора.
    internal void UpdateText(Cue value)
    {
        Segment = value;
        PropertyChanged?.Invoke(this, new(nameof(Text)));
        PropertyChanged?.Invoke(this, new(nameof(Segment)));
    }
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
        // Через несколько вложенных реплик всё ещё может звучать первый голос.
        int latestEnd = 0;
        int first = 0;
        while (first < cues.Count)
        {
            int next = first + 1;
            latestEnd = Math.Max(latestEnd, cues[first].End);
            while (next < cues.Count)
            {
                if (Continues(cues[next - 1], cues[next]))
                {
                    latestEnd = Math.Max(latestEnd, cues[next].End);
                    next++;
                }
                else if (next + 1 < cues.Count && latestEnd <= cues[next].Start &&
                    JoinsPhrase(cues[next - 1], cues[next], cues[next + 1], singleSpeaker))
                {
                    // Если слово завершает фразу, правый сосед нужен для
                    // сверки голоса, но откроет собственную реплику.
                    var middle = cues[next];
                    latestEnd = middle.End;
                    next++;
                    if (middle.Text.TrimEnd().EndsWith('.')) break;
                    latestEnd = cues[next].End;
                    next++;
                }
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

    // Для пропуска нужны два исходных фрагмента с одинаковым непустым ID.
    // Проверка Continues сохраняет общую границу паузы 3000 мс и пунктуацию.
    private static bool JoinsPhrase(Cue left, Cue middle, Cue right, bool monologue)
    {
        if (!string.IsNullOrWhiteSpace(middle.Speaker) || middle.Start >= middle.End ||
            middle.End > right.Start || !Continues(left, right)) return false;
        var original = middle.Text.Trim();
        var text = original.ToLowerInvariant();
        if (monologue && text is ("в" or "во" or "к" or "ко" or "с" or "со" or "у" or "о" or "об" or "из" or "на" or
            "по" or "за" or "от" or "до" or "для" or "под" or "при" or "без" or "про" or "над" or "через")) return true;

        // Короткое продолжение должно примыкать хотя бы к одной из частей.
        // Не присваиваем чужой ответ. Вставное «…, да, …» допускается лишь
        // на одном кадре GigaAM сразу после запятой.
        var before = middle.Start - left.End;
        var after = right.Start - middle.End;
        if (middle.End - middle.Start > 1000) return false;
        // У «18 000» пауза между группами разрядов бывает длиннее,
        // чем между словами. Общий предел в три секунды уже проверен.
        if (text.Length == 3 && text.All(char.IsDigit) && char.IsDigit(left.Text.TrimEnd().LastOrDefault())) return true;
        if (Math.Min(before, after) > 400) return false;
        // Для нескольких слов проверяем оба края и начало ответа.
        if (original.Any(char.IsWhiteSpace) && (char.IsUpper(original[0]) || Math.Max(before, after) > 400)) return false;
        if (text.Trim(" ,:;–—-«»“”\"'().!?…".ToCharArray()) is
            "да" or "нет" or "ага" or "угу" or "неа" or "ок" or "окей" or "ладно" or "хорошо" or
            "понятно" or "конечно" or "спасибо")
            return original == "да," && left.Text.TrimEnd().EndsWith(',') &&
                middle.End - middle.Start == 40 && before <= 400;

        // Точка допускается лишь в конце короткого продолжения перед
        // началом следующего предложения. Segments закроет здесь реплику.
        if (text.EndsWith('.') && before <= 400 && char.IsUpper(right.Text.TrimStart().FirstOrDefault()))
            text = text[..^1];
        return !text.Any(c => ".!?…".Contains(c));
    }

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
