using System.Globalization;
using System.Text.RegularExpressions;

namespace Audio2TXT;

// Изменения создают новый список или справочник. Снимки для отмены,
// сравнения и уже отправленного PATCH остаются неизменными.
internal sealed partial record Transcript
{
    internal Transcript Editable(bool manual) => manual ? this : this with { Cues = [.. ReadingParagraph.Segments(this, false)] };
    internal bool Matches(Transcript? other) => other != null && Cues.SequenceEqual(other.Cues) &&
        Speakers.Count == other.Speakers.Count && Speakers.All(x => other.Speakers.GetValueOrDefault(x.Key) == x.Value);
    internal int Empty => Cues.FindIndex(x => string.IsNullOrWhiteSpace(x.Text));
    internal static string Clean(string value) => string.Join(" ", value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    // Аудиодекодер и кабинет могут разойтись на несколько миллисекунд.
    // Подгоняем лишь исходящий снимок и только если все реплики помещаются.
    internal Transcript Submitted(int? duration = null)
    {
        bool fit = duration > 0 && Cues.All(x => x.Start < duration);
        return this with
        {
            Speakers = Speakers.ToDictionary(x => x.Key, x => Clean(x.Value)),
            Cues = Cues.Select(x => x with
            {
                End = fit ? Math.Min(x.End, duration!.Value) : x.End, Text = Clean(x.Text)
            }).ToList()
        };
    }

    internal Transcript Replace(int index, Cue value)
    {
        var result = this with { Cues = [.. Cues] };
        result.Cues[index] = value;
        return result;
    }

    internal Transcript Split(int index, int caret)
    {
        var row = Cues[index];
        var left = row.Text[..caret].Trim();
        var right = row.Text[caret..].Trim();
        if (left.Length == 0 || right.Length == 0) throw new InvalidDataException("Поставьте курсор внутри реплики.");
        if (Cues.Count >= 20000) throw new InvalidDataException("В расшифровке уже 20 000 реплик.");
        // WPF считает смещение в UTF-16. Длительность оцениваем по числу
        // видимых символов как на Mac, сохраняя порядок при перебиваниях.
        double fraction = (double)new StringInfo(row.Text[..caret]).LengthInTextElements / new StringInfo(row.Text).LengthInTextElements;
        int cut = row.Start + (int)Math.Round((row.End - row.Start) * fraction, MidpointRounding.AwayFromZero);
        if (index + 1 < Cues.Count) cut = Math.Min(cut, Cues[index + 1].Start);
        if (cut <= row.Start || cut >= row.End) throw new InvalidDataException("Уточните время реплики перед разделением.");
        var result = Replace(index, row with { End = cut, Text = left });
        result.Cues.Insert(index + 1, row with { Start = cut, Text = right });
        return result;
    }

    internal Transcript Join(int index)
    {
        if (index + 1 == Cues.Count) return this;
        var a = Cues[index];
        var b = Cues[index + 1];
        var result = Replace(index, a with { End = Math.Max(a.End, b.End), Text = Clean(a.Text + " " + b.Text) });
        result.Cues.RemoveAt(index + 1);
        return result;
    }

    internal Transcript MergeSpeakers(string from, string to)
    {
        if (from == to) return this;
        var names = new Dictionary<string, string>(Speakers);
        names.Remove(from);
        return this with { Speakers = names, Cues = Cues.Select(x => x.Speaker == from ? x with { Speaker = to } : x).ToList() };
    }

    internal static string Timecode(int ms) => $"{ms / 3600000:00}:{ms / 60000 % 60:00}:{ms / 1000 % 60:00}.{ms % 1000:000}";
    private static long ParseTime(string value)
    {
        var match = Regex.Match(value.Trim(), @"^(?:([0-9]{1,3}):)?([0-5]?[0-9]):([0-5]?[0-9])(?:[.,]([0-9]{1,3}))?$");
        if (!match.Success) return -1;
        string Field(int n) => match.Groups[n].Value;
        return long.Parse("0" + Field(1)) * 3600000 + int.Parse(Field(2)) * 60000 +
            int.Parse(Field(3)) * 1000 + int.Parse(Field(4).PadRight(3, '0'));
    }

    internal Transcript Retimed(int index, string from, string to, int duration)
    {
        long start = ParseTime(from), end = ParseTime(to);
        if (start < (index == 0 ? 0 : Cues[index - 1].Start) ||
            start > (index + 1 == Cues.Count ? duration : Cues[index + 1].Start) || end <= start || end > duration)
            throw new InvalidDataException("Проверьте порядок и границы реплик. Формат ЧЧ:ММ:СС.мс.");
        return Replace(index, Cues[index] with { Start = (int)start, End = (int)end });
    }

    // В API у реплик нет устойчивых идентификаторов. При повторах интервалов
    // или изменении структуры сравниваем тексты целиком (null). Пустой список
    // означает чистое слияние, остальные индексы выбирает автор.
    internal static (Transcript Result, List<int>? Disputed) Merge(Transcript basis, Transcript mine, Transcript theirs)
    {
        if (basis.Matches(theirs) || mine.Matches(theirs)) return (mine, []);
        if (basis.Matches(mine)) return (theirs, []);
        if (mine.Cues.Count != basis.Cues.Count || theirs.Cues.Count != basis.Cues.Count) return (mine, null);
        var names = new Dictionary<string, string>(theirs.Speakers);
        foreach (var id in basis.Speakers.Keys.Union(mine.Speakers.Keys))
        {
            var before = basis.Speakers.GetValueOrDefault(id);
            var own = mine.Speakers.GetValueOrDefault(id);
            var remote = theirs.Speakers.GetValueOrDefault(id);
            if (own == before) continue;
            if (before != remote && own != remote) return (mine, null);
            if (own == null) names.Remove(id); else names[id] = own;
        }
        var result = mine with { Speakers = names, Cues = [.. mine.Cues] };
        var disputed = new List<int>();
        var seen = new HashSet<(int, int)>();
        for (int i = 0; i < mine.Cues.Count; i++)
        {
            var old = basis.Cues[i];
            var ours = mine.Cues[i];
            var other = theirs.Cues[i];
            var key = (old.Start, old.End);
            if (!seen.Add(key) || key != (ours.Start, ours.End) || key != (other.Start, other.End)) return (mine, null);
            if (ours == old) result.Cues[i] = other;
            else if (other != old && other != ours)
            {
                if (other.Speaker != null && !names.ContainsKey(other.Speaker)) return (mine, null);
                disputed.Add(i);
            }
            if (result.Cues[i].Speaker is string speaker && !names.ContainsKey(speaker)) return (mine, null);
        }
        return (result, disputed);
    }
}

internal sealed class TextHistory
{
    public Transcript? Original { get; set; }
    public Transcript? Previous { get; set; }
    public Transcript? Preview { get; set; }
    public bool Conflict { get; set; }
    public List<int>? Disputed { get; set; }
}

internal sealed partial class Recording
{
    public bool LocalEdited { get; set; }
    public TextHistory DeviceHistory { get; set; } = new();
    internal TextHistory History => Current?.History ?? DeviceHistory;
    internal Transcript? Working => Pending?.Document ?? Cabinet ?? Local;
    internal bool Manual => Pending?.Document != null ? Pending.Manual : Cabinet != null ? DocumentVersion > 0 : LocalEdited;
    internal Transcript? Editable => Working?.Editable(Manual);
    internal int? CardDuration => Current?.Duration;
    internal bool HasServerText => ServerId != null && Current?.HasTranscript != false;

    internal void WriteText(Transcript document)
    {
        var history = History;
        var before = Editable;
        if (!Manual) history.Original ??= before;
        if (history.Disputed != null && before != null &&
            (!before.Cues.Select(x => (x.Start, x.End)).SequenceEqual(document.Cues.Select(x => (x.Start, x.End))) ||
                !ReferenceEquals(before.Speakers, document.Speakers))) history.Disputed = null;
        if (ServerId != null || JobId != null && AccountId != null)
            Pending = (Pending ?? new()) with { Document = document, Manual = true };
        else if (Cabinet != null && Current != null)
        {
            Cabinet = document;
            Link.DocumentVersion = 1;
        }
        else { Local = document; LocalEdited = true; }
    }

    internal void Offer(Transcript result)
    {
        if (Editable is not { } working) { SetLocalText(result); return; }
        var candidate = result.Editable(false);
        if (!working.Matches(candidate)) History.Preview = candidate;
    }

    internal void Resolve(Transcript chosen)
    {
        var h = History;
        var old = Editable;
        if (!chosen.Matches(old)) h.Previous = old;
        if (ReferenceEquals(chosen, h.Preview)) h.Preview = null;
        h.Disputed = null;
        h.Conflict = false;
        if (Cabinet != null && chosen.Matches(Cabinet.Editable(DocumentVersion > 0)))
        {
            if (Pending != null)
                Pending = Pending.Title == null && !Pending.TrashChanged ? null : Pending with { Document = null, Manual = false };
        }
        else WriteText(chosen);
    }
}
