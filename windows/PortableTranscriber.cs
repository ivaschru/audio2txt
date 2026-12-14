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
        bool speakers, IProgress<EngineProgress>? progress = null)
    {
        using var inference = new NativeInference(resources, models);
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
            throw new InvalidOperationException("Для локальной расшифровки установите Microsoft Edge WebView2 Runtime.", ex);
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
            var result = new TaskCompletionSource<Transcript>(TaskCreationOptions.RunContinuationsAsynchronously);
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
                            await web.ExecuteScriptAsync("void window.runAudio2TXT(" + (speakers ? "true" : "false") + ");");
                            break;
                        case "infer":
                            // Keep the STA responsive during CPU inference and
                            // return the answer to this exact private page.
                            var response = await Task.Run(() => inference.Reply(msg));
                            if (!result.Task.IsCompleted) web.PostWebMessageAsJson(response);
                            break;
                        case "progress":
                            progress?.Report(new(msg.GetProperty("label").GetString() ?? "",
                                msg.GetProperty("percent").GetInt32()));
                            break;
                        case "error":
                            Fail(msg.GetProperty("message").GetString() ?? "Не удалось расшифровать запись.");
                            break;
                        case "result":
                            var document = msg.GetProperty("document").Deserialize<Transcript>(Library.Json);
                            if (document is null) Fail("Движок не вернул расшифровку.");
                            else result.TrySetResult(document);
                            break;
                    }
                }
                catch (Exception ex) { result.TrySetException(ex); }
            };
            web.Navigate(expected);
            return await result.Task;
        }
        finally { controller.Close(); }
    }
}
