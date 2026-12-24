using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Audio2TXT;

internal sealed record ModelFile(string File, string Asset, string Digest, string Primary, string Mirror, long Size);
internal sealed record EngineProgress(string Label, int Percent, string? Volume = null)
{
    // При распознавании оставляем прежнюю подпись и проценты. Для загрузки
    // подпись и полоса всегда относятся к одному снимку состояния.
    public string Display => Volume == null ? $"{Label}  {Percent}%" : $"{Label} · {Percent}% · {Volume}";

    internal static EngineProgress Download(long bytes, long total)
    {
        // Короткий словарь или конфигурация могут быть единственными
        // недостающими файлами. Тогда показываем килобайты или байты.
        var (unit, suffix) = total >= 1_000_000 ? (1_000_000, "МБ") :
            total >= 1_000 ? (1_000, "КБ") : (1, "Б");
        return new("Загрузка моделей", (int)Math.Min(99, bytes * 100 / total),
            $"{bytes / unit} из {total / unit} {suffix}");
    }
}

/// <summary>
/// Only setup can contact a model publisher. A transcription only receives
/// local paths. File integrity uses the exact digest format in macOS 1.2.1,
/// including Hugging Face's Git object ID for tokens.txt.
/// </summary>
internal sealed class ModelStore(string resources, string root)
{
    internal static ModelFile[] Manifest(string resources) =>
        JsonSerializer.Deserialize<ModelFile[]>(File.ReadAllText(Path.Combine(resources, "models.json")),
            Library.Json) ?? throw new InvalidDataException("Нет списка моделей Audio2TXT.");

    private readonly ModelFile[] models = Manifest(resources);
    private ModelFile Editor => JsonSerializer.Deserialize<ModelFile>(
        File.ReadAllText(Path.Combine(resources, "editor-model.json")), Library.Json)
        ?? throw new InvalidDataException("Нет описания модели оформления.");
    public bool EditorReady => File.Exists(Path.Combine(root, Editor.File));
    private string Marker => Path.Combine(root, "ready-portable-overlap-v2.windows");
    private readonly SemaphoreSlim setup = new(1, 1);
    private static readonly HttpClient http = new(new SocketsHttpHandler
    {
        ConnectTimeout = TimeSpan.FromSeconds(15)
    }) { Timeout = Timeout.InfiniteTimeSpan };

    // The marker is written only after checking all files. A missing file
    // invalidates it. A user can also re-verify the cache in Settings.
    public bool IsReady => File.Exists(Marker) && models.All(m => File.Exists(Path.Combine(root, m.File)));

    internal static async Task<bool> MatchesAsync(string path, string digest, CancellationToken cancellation = default)
    {
        cancellation.ThrowIfCancellationRequested();
        if (!File.Exists(path)) return false;
        await using var stream = File.OpenRead(path);
        if (digest.Length == 40)
        {
            // SHA-1 is the upstream Git blob address for the small vocabulary.
            // Large model weights and all executables are pinned with SHA-256.
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA1);
            hash.AppendData(Encoding.ASCII.GetBytes($"blob {stream.Length}\0"));
            var data = new byte[8192];
            int n;
            while ((n = await stream.ReadAsync(data, cancellation).ConfigureAwait(false)) > 0) hash.AppendData(data, 0, n);
            return Convert.ToHexStringLower(hash.GetHashAndReset()) == digest;
        }
        var actual = await SHA256.HashDataAsync(stream, cancellation).ConfigureAwait(false);
        return Convert.ToHexStringLower(actual) == digest;
    }

    public async Task EnsureAsync(IProgress<EngineProgress>? progress, bool recheck = false,
                                  CancellationToken cancellation = default, bool includeEditor = false)
    {
        await setup.WaitAsync(cancellation).ConfigureAwait(false);
        try
        {
            // Установка редактора поверх готовых моделей не перечитывает
            // несколько сотен мегабайт GigaAM и разметки говорящих.
            bool speechReady = IsReady && !recheck;
            if (speechReady && (!includeEditor || EditorReady)) return;
            Directory.CreateDirectory(root);
            // Исключаем проверенные файлы до первой отрисовки процентов.
            // HTTP-ответ может не сообщить размер, он известен из models.json.
            progress?.Report(new("Проверка моделей", 0));
            var missing = new List<ModelFile>();
            IEnumerable<ModelFile> requested = speechReady ? Array.Empty<ModelFile>() : models;
            var editor = includeEditor ? Editor : null;
            if (editor != null) requested = requested.Append(editor);
            foreach (var file in requested)
                if (!await MatchesAsync(Path.Combine(root, file.File), file.Digest, cancellation).ConfigureAwait(false))
                {
                    // Если отменить повторную проверку до первого запроса,
                    // старый маркер не должен скрыть уже найденную порчу.
                    if (file != editor) File.Delete(Marker);
                    missing.Add(file);
                }

            long done = 0, total = missing.Sum(file => file.Size);
            foreach (var model in missing)
            {
                // Редактор всегда идёт последним. До первого запроса за ним
                // фиксируем готовность всех моделей обычной расшифровки.
                if (model == editor && !speechReady)
                {
                    File.WriteAllText(Marker, "");
                    speechReady = true;
                }
                var path = Path.Combine(root, model.File);
                // Зеркало начинает с нуля. Предыдущая попытка не входит в done,
                // пока файл не проверен и не перенесён на постоянное место.
                void Report(long received) => progress?.Report(
                    EngineProgress.Download(done + Math.Min(received, model.Size), total));
                cancellation.ThrowIfCancellationRequested();
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                // Replace a cache entry only after a complete, verified
                // download. A retry reuses every previously verified file.
                var partial = path + "." + Guid.NewGuid().ToString("N") + ".part";
                try
                {
                    try { await Fetch(model.Primary, partial, model.Digest, Report, cancellation).ConfigureAwait(false); }
                    // Таймаут соединения допускает зеркало, отмена всей загрузки — нет.
                    catch (Exception ex) when (model.Mirror.Length > 0 && !cancellation.IsCancellationRequested &&
                        ex is HttpRequestException or OperationCanceledException or InvalidDataException or HttpIOException)
                    {
                        await Fetch(model.Mirror, partial, model.Digest, Report, cancellation).ConfigureAwait(false);
                    }
                    cancellation.ThrowIfCancellationRequested();
                    File.Move(partial, path, overwrite: true);
                    done += model.Size;
                }
                finally { File.Delete(partial); }
            }
            cancellation.ThrowIfCancellationRequested();
            if (!speechReady) File.WriteAllText(Marker, "");
            progress?.Report(new("Модели загружены", 100));
        }
        finally { setup.Release(); }
    }

    private static async Task Fetch(string url, string path, string digest, Action<long> report,
                                    CancellationToken cancellation)
    {
        cancellation.ThrowIfCancellationRequested();
        report(0);
        // Timeout inactivity, not total download time. A slow connection can
        // still finish a large encoder, and a stalled primary yields to its mirror.
        using var idle = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        idle.CancelAfter(TimeSpan.FromSeconds(30));
        using var response = await http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, idle.Token).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        await using var input = await response.Content.ReadAsStreamAsync(idle.Token).ConfigureAwait(false);
        await using (var output = File.Create(path))
        {
            var buffer = new byte[128 * 1024];
            long previous = 0;
            while (true)
            {
                idle.CancelAfter(TimeSpan.FromSeconds(30));
                int n = await input.ReadAsync(buffer, idle.Token).ConfigureAwait(false);
                if (n == 0) break;
                await output.WriteAsync(buffer.AsMemory(0, n), cancellation).ConfigureAwait(false);
                if (Environment.TickCount64 - previous < 250) continue;
                report(output.Position);
                previous = Environment.TickCount64;
            }
            report(output.Position);
        }
        if (!await MatchesAsync(path, digest, cancellation).ConfigureAwait(false))
            throw new InvalidDataException($"Не совпала контрольная сумма модели {Path.GetFileName(new Uri(url).LocalPath)}.");
    }
}
