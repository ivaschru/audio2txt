using System.Net;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Audio2TXT;

internal sealed class CloudHttpException(HttpStatusCode status, string message, string? code = null) : Exception(message)
{
    public HttpStatusCode Status { get; } = status;
    // Код 409 также означает занятую очередь или истекшее задание.
    internal bool BalanceRejected => (int)Status == 402 ||
        ((int)Status == 409 && Message == "Недостаточно средств на балансе.");
    internal bool Retryable => (int)Status is 408 or 500 or 502 or 503 or 504 || (int)Status == 429 && code == "queue_full";
}

internal sealed record CloudBalance(string? AvailableTime, long? AvailableKopecks)
{
    [JsonPropertyName("available_time")] public string? TimeSnake { init => AvailableTime = value; }
    [JsonPropertyName("available_kopecks")] public long? AmountSnake { init => AvailableKopecks = value; }
    internal string Display => Regex.Replace(AvailableTime ?? "—", @"(?<=\d)(?=(?:\d{3})+ мин\b)", "\u202F");
}

internal static class UploadRetry
{
    // Только повторяемые этапы передачи. Клиент заново собирает запрос
    // с прежним fingerprint, Upload-Offset или uploadId. Платный /start
    // в этот цикл не входит даже при потере ответа.
    internal static async Task<T> Send<T>(Func<Task<T>> request, Func<int, Task>? wait = null)
    {
        for (int attempt = 0; ; attempt++)
        {
            try { return await request(); }
            catch (Exception ex) when (attempt < 3 && Transient(ex))
            {
                int milliseconds = 1000 << attempt;
                await (wait?.Invoke(milliseconds) ?? Task.Delay(milliseconds));
            }
        }
    }

    private static bool Transient(Exception ex) => ex is CloudHttpException { Retryable: true } ||
        ex is TaskCanceledException { InnerException: TimeoutException } ||
        ex is HttpRequestException { HttpRequestError: HttpRequestError.ConnectionError or
            HttpRequestError.NameResolutionError or HttpRequestError.ResponseEnded };
}
