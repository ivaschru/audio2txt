using System.IO.Compression;
using System.Text;
using System.Text.Json;
using System.Xml.Linq;

namespace Audio2TXT;

internal static partial class TranscriptExport
{
    internal const string Filter = "Текст TXT|*.txt|Документ DOCX|*.docx|Документ PDF|*.pdf|CSV|*.csv|JSON|*.json|Субтитры SRT|*.srt|Субтитры VTT|*.vtt";
    private static readonly UTF8Encoding Utf8 = new(false);

    // Одинаковое имя для диалога сохранения и файла из буфера. Правила
    // Windows нужны и в переносимых тестах, где ОС разрешает другие символы.
    internal static string FileName(string title, string extension)
    {
        var name = string.Concat(title.Select(c => c < ' ' || "<>:\"/\\|?*".Contains(c) ? '_' : c))
            .Trim().TrimEnd('.', ' ');
        if (name.Length == 0) name = "Расшифровка";

        // В Windows имена устройств зарезервированы и с расширением,
        // например NUL.txt. При копировании диалога для исправления имени нет.
        var stem = name.Split('.', 2)[0].TrimEnd().ToUpperInvariant();
        if (stem is "CON" or "PRN" or "AUX" or "NUL" ||
            stem.Length == 4 && stem[..3] is "COM" or "LPT" && "123456789¹²³".Contains(stem[3]))
            name = "_" + name;
        return name + "." + extension;
    }

    private static string Time(int ms, bool comma = false) =>
        TimeSpan.FromMilliseconds(ms).ToString(comma ? @"hh\:mm\:ss\,fff" : @"hh\:mm\:ss\.fff");
    private static string Body(Transcript document, Cue cue, bool names)
    {
        var name = names ? document.SpeakerName(cue) : "";
        return name.Length > 0 ? name + ": " + cue.Text : cue.Text;
    }

    private static IEnumerable<string> Lines(Transcript document, IEnumerable<Cue> segments, bool names, bool times) =>
        segments.Select(x => (times ? $"[{Time(x.Start)}] " : "") + Body(document, x, names));

    internal static string Plain(Transcript document, bool names, bool times, bool edited = false) =>
        string.Join("\n\n", Lines(document, ReadingParagraph.Segments(document, edited), names, times)) + "\n";

    internal static void Save(string path, Transcript document, string title, bool names, bool times, bool edited = false)
    {
        var segments = ReadingParagraph.Segments(document, edited);
        var lines = Lines(document, segments, names, times);
        switch (Path.GetExtension(path).ToLowerInvariant())
        {
            case ".txt":
                File.WriteAllText(path, Plain(document, names, times, edited), Utf8);
                break;
            case ".srt":
                File.WriteAllText(path, Subtitles(document, segments, names, true), Utf8);
                break;
            case ".vtt":
                File.WriteAllText(path, Subtitles(document, segments, names, false), Utf8);
                break;
            case ".csv":
                // Keep time columns independent of the plain-text preference.
                var rows = segments.Select(c => $"{Time(c.Start)};{Time(c.End)};{Csv(document.SpeakerName(c), names)};{Csv(c.Text, true)}");
                File.WriteAllText(path, "Начало;Конец;Говорящий;Текст\r\n" + string.Join("\r\n", rows) + "\r\n", new UTF8Encoding(true));
                break;
            case ".json":
                // Export uses display names and milliseconds. Sync and the
                // diagnostic CLI use the engine contract with speaker IDs.
                var data = new { title, cues = segments.Select(c => new
                {
                    start_ms = c.Start, end_ms = c.End,
                    speaker = names && c.Speaker != null ? document.Speakers.GetValueOrDefault(c.Speaker) : null,
                    text = c.Text
                }) };
                File.WriteAllText(path, JsonSerializer.Serialize(data, Library.Json), Utf8);
                break;
            case ".docx":
                Word(path, title, lines);
                break;
            case ".pdf":
                Pdf(path, title, lines);
                break;
            default:
                throw new InvalidDataException("Выберите формат экспорта из списка.");
        }
    }

    private static string Csv(string value, bool include)
    {
        if (!include) return "\"\"";
        // Text is user-controlled. Prevent spreadsheet formula evaluation,
        // including formulas prefixed with whitespace or control characters.
        var text = value.TrimStart();
        if (value.StartsWith('\t') || value.StartsWith('\n') || value.StartsWith('\r') ||
            text.Length != 0 && "=+-@".Contains(text[0])) value = "'" + value;
        return "\"" + value.Replace("\"", "\"\"") + "\"";
    }
    private static string Subtitles(Transcript document, IEnumerable<Cue> segments, bool names, bool srt)
    {
        var result = new StringBuilder(srt ? "" : "WEBVTT\n\n");
        int number = 1;
        foreach (var cue in segments)
        {
            result.Append(number++).Append('\n');
            result.Append(Time(cue.Start, srt)).Append(" --> ").Append(Time(cue.End, srt)).Append('\n');
            // Escape markup in both subtitle formats and keep blank lines
            // exclusively for the boundary between two cues.
            var text = string.Join("\n", Body(document, cue, names).ReplaceLineEndings("\n")
                .Split('\n', StringSplitOptions.RemoveEmptyEntries));
            result.Append(text.Replace("&", "&amp;").Replace("<", "&lt;").Replace(">", "&gt;")).Append("\n\n");
        }
        if (number > 1) result.Length--;
        return result.ToString();
    }

    private static void Word(string path, string title, IEnumerable<string> lines)
    {
        using var file = File.Create(path);
        using var zip = new ZipArchive(file, ZipArchiveMode.Create);
        void Entry(string name, string text)
        {
            using var stream = zip.CreateEntry(name).Open();
            using var writer = new StreamWriter(stream, Utf8);
            writer.Write(text);
        }
        Entry("[Content_Types].xml",
            """<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>""");
        Entry("_rels/.rels",
            """<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>""");
        XNamespace w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main";
        XElement Paragraph(string value, bool heading = false)
        {
            var run = new XElement(w + "r");
            if (heading) run.Add(new XElement(w + "rPr", new XElement(w + "b"),
                new XElement(w + "sz", new XAttribute(w + "val", 28))));
            foreach (var line in value.Replace("\r", "").Split('\n'))
            {
                if (run.Elements(w + "t").Any()) run.Add(new XElement(w + "br"));
                run.Add(new XElement(w + "t", new XAttribute(XNamespace.Xml + "space", "preserve"), line));
            }
            return new XElement(w + "p", run);
        }
        var document = new XElement(w + "document",
            new XElement(w + "body", Paragraph(title, true), lines.Select(line => Paragraph(line))));
        Entry("word/document.xml", document.ToString(SaveOptions.DisableFormatting));
    }

}
