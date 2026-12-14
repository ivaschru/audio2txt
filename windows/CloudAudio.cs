using NAudio.Wave;

namespace Audio2TXT;

internal static class CloudAudio
{
    // Файл можно переименовать при импорте. Пропускаем без преобразования
    // только узнаваемые звуковые форматы. Контейнеры MP4 (включая M4A),
    // Matroska, Ogg и неизвестные файлы могут содержать видео.
    private static bool IsAudio(string path)
    {
        using var source = File.OpenRead(path);
        Span<byte> header = stackalloc byte[12];
        int length = source.ReadAtLeast(header, header.Length, throwOnEndOfStream: false);
        if (length < header.Length) return false;
        return Path.GetExtension(path).ToLowerInvariant() switch
        {
            ".wav" => header.StartsWith("RIFF"u8) && header[8..].StartsWith("WAVE"u8),
            ".aiff" or ".aif" => header.StartsWith("FORM"u8) &&
                (header[8..].StartsWith("AIFF"u8) || header[8..].StartsWith("AIFC"u8)),
            ".flac" => header.StartsWith("fLaC"u8),
            ".caf" => header.StartsWith("caff"u8),
            ".mp3" or ".aac" => header.StartsWith("ID3"u8) || header is [0xff, >= 0xe0, ..],
            _ => false
        };
    }

    internal static async Task<string> UploadAsync(string source, Func<WaveFileWriter, Task> extract,
        Func<string, Task<string>> upload)
    {
        if (IsAudio(source)) return await upload(source);

        // Декодер отдаёт только первую звуковую дорожку, mono PCM16 16 кГц.
        // Закрываем WAV до расчёта хеша и отправки, чтобы записать длину.
        var folder = Directory.CreateTempSubdirectory("Audio2TXT-upload-");
        var path = Path.Combine(folder.FullName, "audio.wav");
        try
        {
            using (var wave = new WaveFileWriter(path, new WaveFormat(16000, 16, 1)))
            {
                await extract(wave);
                if (wave.Length == 0) throw new InvalidDataException("В записи нет звука.");
            }
            return await upload(path);
        }
        finally
        {
            // Ошибка декодирования или сети не должна оставлять копию записи.
            File.Delete(path);
            folder.Delete();
        }
    }
}
