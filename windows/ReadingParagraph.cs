namespace Audio2TXT;

// Для чтения, копирования и экспорта строим одни и те же интервалы.
// В библиотеке и протоколе синхронизации остаётся исходный документ.
internal sealed record ReadingParagraph(string Speaker, Cue Segment)
{
    public string Text => Segment.Text;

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
        int first = 0;
        while (first < cues.Count)
        {
            int next = first + 1;
            while (next < cues.Count && Continues(cues[next - 1], cues[next])) next++;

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
