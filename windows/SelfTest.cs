using System.IO.Compression;
using System.Text.Json;

namespace Audio2TXT;

internal static class SelfTest
{
    private static void CheckPlaybackSeek()
    {
        var actions = new List<string>();
        var seek = new PlaybackSeek(() => actions.Add("pause"),
            t => actions.Add($"seek {(int)t.TotalMilliseconds}"), () => actions.Add("play"));
        var target = TimeSpan.FromMilliseconds(15837);
        seek.Begin(true);
        seek.Change(TimeSpan.FromSeconds(8));
        seek.Change(target);
        if (!seek.Dragging || !actions.SequenceEqual(["pause"]))
            throw new InvalidDataException("Плеер должен оставаться на паузе во время перемотки.");
        seek.Finish(target, false);
        if (seek.Dragging || !actions.SequenceEqual(["pause", "seek 15837", "play"]))
            throw new InvalidDataException("После перемотки нужен один переход с возобновлением.");

        // До первого запуска и после ручной паузы звук не включается.
        actions.Clear();
        seek.Begin(false);
        seek.Change(TimeSpan.FromSeconds(2));
        seek.Finish(target, false);
        if (!actions.SequenceEqual(["seek 15837"]))
            throw new InvalidDataException("Переход с паузы не должен запускать звук.");

        actions.Clear();
        seek.Begin(true);
        seek.Finish(target, true);
        seek.Change(TimeSpan.FromSeconds(1));
        if (!actions.SequenceEqual(["pause", "play", "seek 1000"]))
            throw new InvalidDataException("Отмена перемотки и переход с клавиатуры не сработали.");

        actions.Clear();
        seek.Begin(true);
        seek.Reset();
        seek.Finish(target, false);
        if (!actions.SequenceEqual(["pause"]))
            throw new InvalidDataException("Перемотка не должна переезжать в другую запись.");
    }

    private static void CheckReadingParagraphs()
    {
        // Одна фраза проходит через техническую границу 15 секунд и паузу
        // ровно в три секунды. Все три позиции нужны и после группировки.
        var document = new Transcript(new() { ["1"] = "Иван", ["2"] = "Иван" }, [
            new(0, 15000, "1", " Говорил с "),
            new(15000, 17500, "1", " ним "),
            new(20500, 21000, "1", "вчера."),
            new(21000, 22000, "1", "После точки"),
            new(25001, 26000, "1", "После паузы"),
            new(26000, 27000, "2", "Тёзка"),
            new(27000, 27500, null, "Один"),
            new(27500, 28000, null, "Два"),
            new(28000, 28500, " ", "Три"),
            new(28500, 29000, " ", "Четыре")
        ]);
        var before = document.Cues.ToArray();
        var rows = ReadingParagraph.From(document).ToArray();
        if (rows.Length != 8 || rows[0].Speaker != "Иван" || rows[0].Text != "Говорил с ним вчера." ||
            rows[0].Cues.Count != 3 || !rows.SelectMany(row => row.Cues).SequenceEqual(before) ||
            !document.Cues.SequenceEqual(before))
            throw new InvalidDataException("Границы абзацев или исходные таймкоды не сохранились.");

        foreach (var ending in new[] { ".", "!", "?", "…", ".»", "?”", "!’", "…\"", ".'", "?)", "!»)] " })
        {
            var split = new Transcript(new(), [new(0, 500, "1", "Слово" + ending), new(500, 1000, "1", "Дальше")]);
            if (ReadingParagraph.From(split).Count() != 2)
                throw new InvalidDataException("Пропущен конец фразы " + ending);
        }
    }

    public static void Run(string? report)
    {
        var root = Path.Combine(Path.GetTempPath(), $"audio2txt-self-test-{Guid.NewGuid():N}");
        try
        {
            CheckReadingParagraphs();
            CheckPlaybackSeek();
            var library = new Library(root);
            var document = new Transcript(new() { ["s1"] = "Говорящий 1" },
                Enumerable.Range(0, 120).Select(i => new Cue(i * 1200, i * 1200 + 1000, "s1", $"Реплика {i + 1}")).ToList());
            var item = new Recording { Title = "Проверка", Duration = 144000, Local = document };
            library.Add(item);
            var restored = new Library(root).Items.Single();
            if (restored.Local?.Cues.Count != 120 || restored.Id != item.Id)
                throw new InvalidDataException("Библиотека не прочитала сохранённый результат.");

            foreach (var ext in new[] { "txt", "docx", "json", "csv", "srt", "vtt" })
                TranscriptExport.Save(Path.Combine(root, $"export.{ext}"), document, item.Title, false, false);
#if WINDOWS
            TranscriptExport.Save(Path.Combine(root, "export.pdf"), document, item.Title, true, true);
            if (!File.ReadAllBytes(Path.Combine(root, "export.pdf")).AsSpan().StartsWith("%PDF-"u8))
                throw new InvalidDataException("PDF не сформирован.");
#endif
            if (!File.ReadAllText(Path.Combine(root, "export.csv")).StartsWith("Начало;Конец;Говорящий;Текст\r\n") ||
                File.ReadAllText(Path.Combine(root, "export.txt")) != TranscriptExport.Plain(document, false, false) ||
                !File.ReadAllText(Path.Combine(root, "export.vtt")).StartsWith("WEBVTT\n\n1\n00:00:00.000 --> 00:00:01.000\n"))
                throw new InvalidDataException("Форматы текста не совпали с контрактом Mac.");
            var subtitles = File.ReadAllText(Path.Combine(root, "export.srt"));
            if (!subtitles.Contains("00:02:22,800 --> 00:02:23,800") ||
                subtitles.Contains("Говорящий") || !subtitles.Contains("Реплика 120"))
                throw new InvalidDataException("Таймкоды субтитров не совпали с расшифровкой.");
            using (var docx = ZipFile.OpenRead(Path.Combine(root, "export.docx")))
                if (docx.GetEntry("word/document.xml") is null) throw new InvalidDataException("Не сформирован DOCX.");
            using var json = JsonDocument.Parse(File.ReadAllText(Path.Combine(root, "export.json")));
            if (json.RootElement.GetProperty("cues").GetArrayLength() != 120 ||
                json.RootElement.GetProperty("title").GetString() != item.Title ||
                json.RootElement.GetProperty("cues")[0].GetProperty("speaker").ValueKind != JsonValueKind.Null ||
                json.RootElement.GetProperty("cues")[119].GetProperty("start_ms").GetInt32() != 142800)
                throw new InvalidDataException("JSON неверно учитывает настройки экспорта.");
            if (report is not null) File.WriteAllText(report, "Перемотка, абзацы, библиотека и экспорт 120 реплик прошли проверку.");
        }
        finally
        {
            if (Directory.Exists(root)) Directory.Delete(root, recursive: true);
        }
    }
}
