using System.IO.Compression;
using System.Text.Json;

namespace Audio2TXT;

internal static class SelfTest
{
    public static void Run(string? report)
    {
        var root = Path.Combine(Path.GetTempPath(), $"audio2txt-self-test-{Guid.NewGuid():N}");
        try
        {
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
            if (report is not null) File.WriteAllText(report, "Библиотека и экспорт 120 реплик прошли проверку.");
        }
        finally
        {
            if (Directory.Exists(root)) Directory.Delete(root, recursive: true);
        }
    }
}
