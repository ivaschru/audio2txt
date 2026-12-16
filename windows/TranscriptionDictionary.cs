using System.Text;
using System.Text.RegularExpressions;

namespace Audio2TXT;

// Сохраняем те же ключи настроек, которые уже читает диктовка. Каждый запуск
// видит неизменный снимок, даже если пользователь редактирует словарь, пока
// загружается модель или обрабатываются следующие фрагменты длинной записи.
internal sealed class TranscriptionDictionary
{
    // Тот же неизменный снимок читается из индекса после перезапуска.
    // В StartPayload остаются имена полей действующего API.
    public string Hints { get; }
    public string Spelling { get; }
    public bool BuiltinsEnabled { get; }

    [System.Text.Json.Serialization.JsonConstructor]
    public TranscriptionDictionary(string hints, string spelling, bool builtinsEnabled)
    {
        Hints = hints;
        Spelling = spelling;
        BuiltinsEnabled = builtinsEnabled;
    }

    internal TranscriptionDictionary(Settings settings) : this(
        settings.ActiveDictionary.Hints.ReplaceLineEndings("\n"),
        settings.ActiveDictionary.Spelling.ReplaceLineEndings("\n"),
        settings.ActiveDictionary.BuiltinsEnabled) { }

    private const string BuiltinSpelling = "фипо = Fippo";

    // Одни и те же разделители и границы действуют при обновлении
    // профиля и при распознавании. Пустая правая часть не задаёт замену.
    private static IEnumerable<(string Source, string Target)> Rules(string spelling)
    {
        foreach (var line in spelling.Split('\n'))
        {
            var separator = line.IndexOfAny(['=', '→']);
            if (separator < 0) continue;
            var source = Words(line[..separator]);
            var target = line[(separator + 1)..].Trim();
            if (source.Length > 0 && target.Length > 0) yield return (source, target);
        }
    }

    internal static string EditableSpelling(string spelling, bool enabled)
    {
        if (!enabled || Rules(spelling).Any(p => p.Source.Equals("фипо", StringComparison.OrdinalIgnoreCase)))
            return spelling;
        return spelling.Length == 0 ? BuiltinSpelling : spelling + "\n" + BuiltinSpelling;
    }

    internal string EffectiveSpelling => EditableSpelling(Spelling, BuiltinsEnabled);

    // Пустой снимок тоже важен. Без тела /start возьмёт настройки кабинета,
    // которые могут отличаться от выбранных для этой расшифровки на ПК.
    internal object StartPayload() => new { dictionary = new { hints = Hints, spelling = Spelling, builtinsEnabled = BuiltinsEnabled } };

    private static string Words(string phrase) =>
        string.Join(" ", phrase.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    // В формате Sherpa двоеточие задаёт вес. Как и в воркере диктовки,
    // оставляем только текст и задаём единый вес в настройках модели.
    internal string Hotwords => string.Join("\n", Hints.ToLowerInvariant()
        .Replace(':', ' ').Replace('\0', ' ').Split('\n').Select(Words)
        .Where(x => x.Length != 0).Distinct(StringComparer.Ordinal));

    internal Transcript Apply(Transcript document, bool speakers)
    {
        var pairs = Rules(EffectiveSpelling).ToList();
        if (pairs.Count == 0) return document;

        // Первым подходит самое длинное совпадение, при равенстве сохраняем
        // порядок из настроек. Сопоставляем лишь исходный текст за один проход.
        var rules = pairs.OrderByDescending(pair => pair.Source.Length).ToArray();
        var alternatives = rules.Select(pair =>
            "(" + string.Join(@"\s+", pair.Source.Split(' ').Select(Regex.Escape)) + ")");
        const string word = @"[\p{L}\p{M}\p{N}_]";
        var pattern = new Regex($"(?<!{word})(?:{string.Join("|", alternatives)})(?!{word})",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        var cues = document.Cues;
        var result = new List<Cue>(cues.Count);
        for (int first = 0, next; first < cues.Count; first = next)
        {
            // При разделении голосов две неизвестные метки не подтверждают,
            // что говорит один человек. Без разделения границы технические.
            var speaker = cues[first].Speaker;
            next = first + 1;
            while (next < cues.Count && speaker == cues[next].Speaker &&
                (!speakers || !string.IsNullOrWhiteSpace(speaker))) next++;

            var run = cues.GetRange(first, next - first);
            var text = string.Join(" ", run.Select(cue => cue.Text));
            var match = pattern.Match(text);
            if (!match.Success)
            {
                result.AddRange(run);
                continue;
            }
            var output = new StringBuilder();
            int offset = 0, boundary = 0;
            for (int i = first; i < next; i++)
            {
                var cue = cues[i];
                boundary += cue.Text.Length;
                // Если замена захватывает следующий фрагмент, у результата
                // будет интервал обеих реплик. Все остальные границы остаются
                // на своих местах независимо от новой длины написания.
                while (match.Success && match.Index < boundary)
                {
                    int group = 1;
                    while (!match.Groups[group].Success) group++;
                    var target = rules[group - 1].Target;
                    if (match.ValueSpan.SequenceEqual(target))
                    {
                        // Фраза уже написана верно. Даже если правило нашло
                        // её на стыке, склеивать соседние реплики не нужно.
                        match = match.NextMatch();
                        continue;
                    }
                    output.Append(text, offset, match.Index - offset);
                    output.Append(target);
                    offset = match.Index + match.Length;
                    match = match.NextMatch();
                    while (offset > boundary)
                    {
                        var following = cues[++i];
                        boundary += 1 + following.Text.Length;
                        cue = cue with { End = Math.Max(cue.End, following.End) };
                    }
                }
                output.Append(text, offset, boundary - offset);
                result.Add(cue with { Text = output.ToString() });
                output.Clear();
                offset = ++boundary; // Пропускаем пробел, добавленный string.Join.
            }
        }
        return document with { Cues = result };
    }
}
