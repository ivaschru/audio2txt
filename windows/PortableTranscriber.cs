using NAudio.Wave;
using System.Text.Json;
using System.Windows.Interop;
using Microsoft.Web.WebView2.Core;

namespace Audio2TXT;

/// <summary>
/// WebView2 substitutes for WKWebView. All decoding, speaker labels, time
/// boundaries and overlap recovery live in the locked macOS release assets.
/// The host accepts a completed document, never a command to read a path.
/// </summary>
internal static class PortableTranscriber
{
    internal static async Task<Transcript> TranscribeAsync(string resources, string models, string audio,
        bool speakers, IProgress<EngineProgress>? progress = null, TranscriptionDictionary? dictionary = null,
        Settings? settings = null, int durationMs = 0, CancellationToken token = default)
    {
        using var inference = await Task.Run(() => new NativeInference(resources, models), token);
        token.ThrowIfCancellationRequested();
        var document = await RunAsync(resources, models, audio, speakers, progress, inference, null, settings, durationMs, token)
            ?? throw new InvalidDataException("Движок не вернул расшифровку.");
        // Правила применяем к готовому локальному тексту после восстановления
        // перебиваний. Облачный текст уже обработал сервер. Диагностический
        // CLI по-прежнему сравнивает исходный результат движка без настроек.
        return dictionary is null ? document : await Task.Run(() => dictionary.Apply(document, speakers));
    }

    internal static Task ExtractAudioAsync(string resources, string models, string audio, WaveFileWriter wave) =>
        RunAsync(resources, models, audio, false, null, null, wave);

    private static async Task<Transcript?> RunAsync(string resources, string models, string audio,
        bool speakers, IProgress<EngineProgress>? progress, NativeInference? inference, WaveFileWriter? wave,
        Settings? settings = null, int durationMs = 0, CancellationToken token = default)
    {
        using var origin = new EngineOrigin(resources, models, audio);
        // Keep the top-level WPF window independent: CLI checks and jobs that
        // continue while the library is in the tray also need an STA and HWND.
        using var window = new HwndSource(new HwndSourceParameters("Audio2TXT Local")
            { Width = 1, Height = 1, WindowStyle = 0 });
        string profile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Audio2TXT", "WebView2");
        CoreWebView2Environment environment;
        try
        {
            environment = await CoreWebView2Environment.CreateAsync(userDataFolder: profile);
        }
        catch (WebView2RuntimeNotFoundException ex)
        {
            throw new InvalidOperationException("Для обработки записи установите Microsoft Edge WebView2 Runtime.", ex);
        }
        // OPFS is used for the normalized audio. The workers remove their
        // scratch files in finally. InPrivate also discards per-job model
        // caches and cookies after the corresponding browser closes.
        var options = environment.CreateCoreWebView2ControllerOptions();
        options.IsInPrivateModeEnabled = true;
        options.ProfileName = "Audio2TXT";
        var controller = await environment.CreateCoreWebView2ControllerAsync(window.Handle, options);
        try
        {
            controller.IsVisible = false;
            var web = controller.CoreWebView2;
            var result = new TaskCompletionSource<Transcript?>(TaskCreationOptions.RunContinuationsAsynchronously);
            // Отмена завершает ожидание JS. Уже начатый ONNX-вызов нельзя
            // прервать освобождением модели. Дожидаемся его перед Dispose.
            var pending = new HashSet<Task<string>>();
            using var registration = token.Register(() => result.TrySetCanceled(token));
            var expected = origin.Page.AbsoluteUri;
            void Fail(string message) => result.TrySetException(new InvalidDataException(message));

            web.NavigationStarting += (_, e) => { if (e.Uri != expected) e.Cancel = true; };
            web.NavigationCompleted += (_, e) =>
            {
                if (!e.IsSuccess) Fail("Не удалось открыть локальный движок (" + e.WebErrorStatus + ").");
            };
            web.ProcessFailed += (_, e) =>
            {
                if (e.ProcessFailedKind is CoreWebView2ProcessFailedKind.BrowserProcessExited
                    or CoreWebView2ProcessFailedKind.RenderProcessExited)
                    Fail("Локальный движок завершился досрочно. Аудиофайл сохранён.");
            };
            web.WebMessageReceived += async (_, e) =>
            {
                if (e.Source != expected || result.Task.IsCompleted) return;
                try
                {
                    using var data = JsonDocument.Parse(e.WebMessageAsJson);
                    var msg = data.RootElement;
                    switch (msg.GetProperty("type").GetString())
                    {
                        case "ready":
                            // Do not await the JS promise inside ExecuteScript.
                            // The shared host sends progress and the final JSON.
                            await web.ExecuteScriptAsync(wave is null
                                ? "void window.runAudio2TXT(" + JsonSerializer.Serialize(speakers) + "," +
                                    JsonSerializer.Serialize(settings?.Rates(speakers) ?? []) + "," +
                                    JsonSerializer.Serialize(durationMs / 1000.0) + "," +
                                    JsonSerializer.Serialize(origin.TrackOffsets) + ");"
                                : "void window.extractCloudAudio();");
                            break;
                        case "pcm" when wave != null:
                            // Подтверждаем блок только после записи. Даже у
                            // длинного видео в памяти один фрагмент дорожки.
                            var bytes = msg.GetProperty("bytes").GetBytesFromBase64();
                            wave.Write(bytes, 0, bytes.Length);
                            web.PostWebMessageAsJson(JsonSerializer.Serialize(new { id = msg.GetProperty("id") }));
                            break;
                        case "extracted" when wave != null:
                            result.TrySetResult(null);
                            break;
                        case "infer" when inference != null:
                            // Keep the STA responsive during CPU inference and
                            // return the answer to this exact private page.
                            var request = Task.Run(() => inference.Reply(msg));
                            pending.Add(request);
                            try
                            {
                                var response = await request;
                                if (!result.Task.IsCompleted) web.PostWebMessageAsJson(response);
                            }
                            finally { pending.Remove(request); }
                            break;
                        case "progress":
                            progress?.Report(new(msg.GetProperty("label").GetString() ?? "",
                                msg.GetProperty("percent").GetInt32()));
                            break;
                        case "error":
                            Fail(msg.GetProperty("message").GetString() ?? "Не удалось расшифровать запись.");
                            break;
                        case "result" when wave is null:
                            var document = msg.GetProperty("document").Deserialize<Transcript>(Library.Json);
                            if (result.TrySetResult(document) && settings != null &&
                                msg.TryGetProperty("timing", out var timing) && timing.ValueKind == JsonValueKind.Object)
                                settings.Remember(speakers, timing.Deserialize<Dictionary<string, double>>()!);
                            break;
                    }
                }
                catch (Exception ex) { result.TrySetException(ex); }
            };
            web.Navigate(expected);
            try { return await result.Task; }
            finally
            {
                // Сообщения об ошибках передаются через result выше.
                await ((Task)Task.WhenAll(pending.ToArray())).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            }
        }
        finally { controller.Close(); }
    }
}
