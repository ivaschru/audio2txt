namespace Audio2TXT;

// Абзац существует только в окне чтения. Храним ссылки на исходные реплики,
// чтобы любой таймкод в заголовке вёл к своей позиции с точностью до миллисекунды.
internal sealed record ReadingParagraph(string Speaker, string Text, IReadOnlyList<Cue> Cues)
{
    public static IEnumerable<ReadingParagraph> From(Transcript document)
    {
        var cues = document.Cues;
        int first = 0;
        while (first < cues.Count)
        {
            int next = first + 1;
            while (next < cues.Count && Continues(cues[next - 1], cues[next])) next++;

            var group = cues.GetRange(first, next - first);
            yield return new ReadingParagraph(document.SpeakerName(group[0]),
                string.Join(" ", group.Select(c => c.Text.Trim())), group);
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
