using System.Net.Http;
using System.Text;

namespace Audio2TXT;

internal enum UsageEvent { Active, TranscriptOk, TranscriptError, DictationOk, DictationError }

internal static class UsageStatistics
{
    // Свой клиент без cookie, перенаправлений и токена кабинета. Остановка
    // статистики не должна отменять работу с записями или загрузку моделей.
    private static readonly HttpClient Client = new(new HttpClientHandler
    {
        AllowAutoRedirect = false, UseCookies = false
    }) { Timeout = TimeSpan.FromSeconds(10) };

    internal static void SetEnabled(Settings settings, bool enabled)
    {
        settings.SendUsage = enabled;
        if (!enabled) Client.CancelPendingRequests();
    }

    internal static HttpRequestMessage? Request(Settings settings, UsageEvent kind, DateTimeOffset now)
    {
        if (!settings.SendUsage) return null;
        if (kind == UsageEvent.Active)
        {
            // Отмечаем день на ПК, не передавая на сервер дату и ID установки.
            var day = DateOnly.FromDateTime(TimeZoneInfo.ConvertTime(now,
                TimeZoneInfo.FindSystemTimeZoneById("Russian Standard Time")).DateTime);
            if (settings.UsageDay >= day) return null;
            settings.UsageDay = day;
        }
        var code = kind switch
        {
            UsageEvent.Active => "active",
            UsageEvent.TranscriptOk => "transcript_ok",
            UsageEvent.TranscriptError => "transcript_error",
            UsageEvent.DictationOk => "dictation_ok",
            UsageEvent.DictationError => "dictation_error",
            _ => throw new ArgumentOutOfRangeException(nameof(kind))
        };
        var request = new HttpRequestMessage(HttpMethod.Post, "https://audio2txt.ru/api/v1/windows/usage");
        request.Headers.UserAgent.ParseAdd("Audio2TXT");
        request.Content = new ByteArrayContent(Encoding.ASCII.GetBytes(code));
        request.Content.Headers.ContentType = new("application/octet-stream");
        return request;
    }

    internal static void Record(Settings settings, UsageEvent kind, Action? saveDay = null)
    {
#if !DEBUG
        if (Request(settings, kind, DateTimeOffset.UtcNow) is not { } request) return;
        // При невозможности сохранить дневную отметку пропускаем отправку.
        // Основное действие не зависит от доступности каталога настроек.
        try { saveDay?.Invoke(); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { request.Dispose(); return; }
        _ = Send(request);
#endif
    }

    // Вне потока распознавания обрабатываем только сетевую операцию.
    // Дату и переключатель читаем в том же потоке UI, что и настройки.
    private static async Task Send(HttpRequestMessage request)
    {
        using (request)
        {
            try { using var response = await Client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead).ConfigureAwait(false); }
            catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException) { }
        }
    }
}
