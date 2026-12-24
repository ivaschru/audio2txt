using System.Diagnostics;
using System.IO.Compression;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;

namespace Audio2TXT;

internal sealed class LocalEngine(string root)
{
    private readonly SemaphoreSlim setup = new(1, 1);
    private string Python => Path.Combine(root, "python", "Scripts", "python.exe");
    private static string Resources => Path.Combine(AppContext.BaseDirectory, "Resources");
    private const string UvArchive = "https://github.com/astral-sh/uv/releases/download/0.11.27/uv-x86_64-pc-windows-msvc.zip";
    private const string UvSha256 = "b7e32288ce0e289dbe94d2cac7adbb008f74f0e038542a2d9969dd50eb7056ee";
    private readonly ModelStore models = new(Resources, root);
    // Декодер установлен рядом со скриптом самим приложением. Из старого
    // окружения нужен только NumPy. RECORD создаёт установщик пакета при
    // установке, поэтому уже настроенная диктовка запускается без сети.
    private string NumpyManifest => Path.Combine(root, "python", "Lib", "site-packages",
        "numpy-2.2.6.dist-info", "RECORD");
    public bool IsReady => models.IsReady;
    public bool EditorReady => models.EditorReady;
    public bool DictationReady => IsReady && File.Exists(Python) && File.Exists(NumpyManifest);
    public event Action<EngineProgress>? Changed;



    // Окно, карточки и диктовка работают на одном диспетчере WPF. Повторный
    // запрос ждёт уже начатую загрузку. Остановка завершает всех ожидающих
    // и не запускает следующую загрузку из очереди за спиной пользователя.
    private Task? modelDownload;
    private CancellationTokenSource? modelCancellation;
    public event Action<bool>? ModelDownloadChanged;
    public void CancelModelDownload() => modelCancellation?.Cancel();

    public async Task EnsureReadyAsync(bool recheck = false, bool includeEditor = false)
    {
        if (modelDownload is { IsCompleted: false } active)
        {
            await active;
            // Запрос диктовки мог присоединиться к загрузке обычной записи.
            // После её отмены await бросит исключение и новой попытки не будет.
            if (!includeEditor || EditorReady) return;
        }
        if (!recheck && IsReady && (!includeEditor || EditorReady)) return;
        await (modelDownload = DownloadModelsAsync(recheck, includeEditor));
    }

    private async Task DownloadModelsAsync(bool recheck, bool includeEditor)
    {
        using var attempt = new CancellationTokenSource();
        modelCancellation = attempt;
        ModelDownloadChanged?.Invoke(true);
        try
        {
            var progress = new Progress<EngineProgress>(p =>
            {
                // Progress отправляет события асинхронно. Не возвращаем
                // полосу на экран после отмены или начала другой попытки.
                if (attempt == modelCancellation && !attempt.IsCancellationRequested) Changed?.Invoke(p);
            });
            await models.EnsureAsync(progress, recheck, attempt.Token, includeEditor);
            attempt.Token.ThrowIfCancellationRequested();
        }
        catch (Exception ex) when (attempt.IsCancellationRequested)
        {
            // Все три места вызова показывают текст исключения в строке статуса.
            throw new OperationCanceledException("Загрузка моделей отменена.", ex, attempt.Token);
        }
        finally
        {
            modelCancellation = null;
            ModelDownloadChanged?.Invoke(false);
        }
    }

    // Only the resident dictation process needs Python. A Windows user
    // transcribing recordings can work without a Python or uv installation.

    public async Task EnsureDictationAsync(bool includeEditor)
    {
        await EnsureReadyAsync(includeEditor: includeEditor);
        await setup.WaitAsync();
        try
        {
            if (DictationReady) return;
            Changed?.Invoke(new("Подготовка диктовки…", 0));
            Directory.CreateDirectory(root);
            var uv = await PrepareUvAsync();
            var environment = new Dictionary<string, string>
            {
                ["UV_PYTHON_INSTALL_DIR"] = Path.Combine(root, "interpreters"),
                ["UV_CACHE_DIR"] = Path.Combine(root, "cache"),
                ["UV_NO_PROGRESS"] = "1",
                ["PYTHONUTF8"] = "1"
            };
            if (!File.Exists(Python))
                await RunAsync(uv, ["--no-config", "venv", "--managed-python", "--python", "3.12", Path.Combine(root, "python")], environment);
            await RunAsync(uv, ["--no-config", "pip", "install", "--python", Python,
                "numpy==2.2.6"], environment);
            Changed?.Invoke(new("Диктовка готова", 100));
        }
        finally { setup.Release(); }
    }

    private async Task<string> PrepareUvAsync()
    {
        var bundled = Path.Combine(Resources, "uv.exe");
        if (File.Exists(bundled)) return bundled;
        var installed = Path.Combine(root, "uv.exe");
        if (File.Exists(installed)) return installed;

        // The small installer fetches the same pinned first-party release
        // as the full one. Authenticate all bytes before they can execute.
        var archive = Path.Combine(root, ".uv-download.zip");
        var executable = installed + ".tmp";
        try
        {
            using var client = new HttpClient { Timeout = TimeSpan.FromMinutes(10) };
            using var response = await client.GetAsync(UvArchive, HttpCompletionOption.ResponseHeadersRead);
            response.EnsureSuccessStatusCode();
            await using (var file = File.Create(archive)) await response.Content.CopyToAsync(file);
            using (var file = File.OpenRead(archive))
            {
                var hash = Convert.ToHexStringLower(await SHA256.HashDataAsync(file));
                if (hash != UvSha256) throw new InvalidDataException("Контрольная сумма установщика движка не совпала.");
            }
            using (var package = ZipFile.OpenRead(archive))
            {
                var entry = package.GetEntry("uv.exe") ?? throw new InvalidDataException("Пакет движка не содержит uv.exe.");
                entry.ExtractToFile(executable, overwrite: true);
            }
            File.Move(executable, installed, overwrite: true);
            return installed;
        }
        finally
        {
            File.Delete(executable);
            File.Delete(archive);
        }
    }

    // Для облака нужен только декодер из дистрибутива, без загрузки моделей.
    public Task ExtractAudioAsync(string audio, NAudio.Wave.WaveFileWriter wave) =>
        PortableTranscriber.ExtractAudioAsync(Resources, root, audio, wave);

    public async Task<Transcript> RecognizeAsync(string audio, bool speakers, TranscriptionDictionary dictionary,
        Settings settings, int duration, IProgress<EngineProgress> progress, CancellationToken token)
    {
        // Отмена одной карточки прекращает только её ожидание загрузки,
        // оставляя доступ к моделям для диктовки и остальных записей.
        await EnsureReadyAsync().WaitAsync(token);
        return await PortableTranscriber.TranscribeAsync(Resources, root, audio, speakers, progress, dictionary,
            settings, duration, token);
    }

    // The test CLI mirrors the Mac entry point. It never uses the account,
    // settings or normal library and cannot download missing models.
    internal static Task<Transcript> TranscribeFileAsync(string modelRoot, string audio, bool speakers) =>
        PortableTranscriber.TranscribeAsync(Resources, modelRoot, audio, speakers);

    internal Process CreateDictationWorker() =>
        Start(Python, ["-I", "-B", "-X", "utf8", "-u", Path.Combine(Resources, "Dictation", "dictation.py"), root], null, redirectInput: true);

    private static Process Start(string executable, IEnumerable<string> args, Dictionary<string, string>? environment, bool redirectInput = false)
    {
        var info = new ProcessStartInfo(executable)
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            RedirectStandardInput = redirectInput,
            StandardOutputEncoding = Encoding.UTF8,
            CreateNoWindow = true,
            WorkingDirectory = Resources
        };
        info.StandardErrorEncoding = Encoding.UTF8;
        foreach (var arg in args) info.ArgumentList.Add(arg);
        foreach (var field in environment ?? []) info.Environment[field.Key] = field.Value;
        var process = Process.Start(info) ?? throw new InvalidOperationException("Не удалось запустить локальный движок.");
        // Sherpa can write rejected BPE tokens to stderr. Drain the pipe
        // without attaching a logger or exposing private dictionary entries.
        if (redirectInput) process.BeginErrorReadLine();
        return process;
    }

    private static async Task RunAsync(string executable, IEnumerable<string> arguments, Dictionary<string, string>? environment = null)
    {
        using var process = Start(executable, arguments, environment);
        // Both pipes are drained concurrently. Setup processes can
        // otherwise wait forever once their stderr or stdout buffers fill.
        var output = process.StandardOutput.ReadToEndAsync();
        var errors = process.StandardError.ReadToEndAsync();
        await process.WaitForExitAsync();
        await output;
        var error = await errors;
        if (process.ExitCode != 0)
            throw new InvalidOperationException(error.Split('\n').Select(x => x.Trim()).LastOrDefault(x => x.Length > 0) ?? "Ошибка локального движка.");
    }
}
