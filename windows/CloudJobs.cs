using System.ComponentModel;
using System.Text.Json.Serialization;

namespace Audio2TXT;

internal sealed record CloudJob(string JobId, string State, string? Message, long? PriceKopecks)
{
    // Match the native Mac client's decoder: the upload and job APIs
    // have used both camelCase and snake_case response fields.
    [JsonPropertyName("job_id")]
    public string? JobSnake { init { if (value is not null) JobId = value; } }
    [JsonPropertyName("price_kopecks")]
    public long? PriceSnake { init => PriceKopecks = value; }
}

// Строка списка и открытая карточка читают один статус записи. Проценты
// загрузки и цена живут только до смены задания или аккаунта. После
// перезапуска по сохранённому JobId снова запрашиваем состояние у сервера.
internal sealed partial class Recording : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;
    private string? cloudStatus;
    [JsonIgnore] public string? CloudStatus
    {
        get => cloudStatus ?? (JobId == null ? null : "Обработка в облаке");
        internal set
        {
            cloudStatus = value;
            PropertyChanged?.Invoke(this, new(nameof(CloudStatus)));
            PropertyChanged?.Invoke(this, new(nameof(State)));
        }
    }

    internal CloudJob? Quote { get; set; }
    internal string? QuoteTitle => Quote?.PriceKopecks is long price
        ? $"Расшифровать за {price / 100m:0.##} ₽" : null;

    internal void ClearCloudStatus()
    {
        Quote = null;
        cloudStatus = null;
        // К моменту завершения задания кабинет мог обновить название,
        // длительность и значок облака и у невыбранной строки.
        PropertyChanged?.Invoke(this, new(null));
    }
}

// Все продолжения работают в диспетчере окна. Синхронизация, обработка на
// ПК и облако делят блокировку конкретной записи. Сетевой запрос по одной
// записи не мешает загружать другие и подтверждать их стоимость.
internal sealed class CloudJobs(Library library, HashSet<Guid> busy, Action<Recording> refresh)
{
    private async Task RunAsync(Recording item, Func<Task> operation)
    {
        if (!busy.Add(item.Id)) return;
        try
        {
            refresh(item);
            await operation();
        }
        catch (Exception ex) { item.CloudStatus = ex.Message; }
        finally
        {
            busy.Remove(item.Id);
            refresh(item);
        }
    }

    internal Task UploadAsync(Recording item, Func<Task<string>> upload)
    {
        if (item.JobId != null) return Task.CompletedTask;
        return RunAsync(item, async () =>
        {
            item.CloudStatus = "Загрузка записи…";
            item.JobId = await upload();
            library.Save();
            item.CloudStatus = "Проверяем состояние обработки…";
        });
    }

    internal Task ConfirmAsync(Recording item, Func<string, Task> start)
    {
        if (item.JobId is not { } id || item.Quote?.JobId != id) return Task.CompletedTask;
        return RunAsync(item, async () =>
        {
            // До следующего ответа о цене повторно отправлять /start нельзя.
            // При потере ответа следующий опрос проверит то же задание.
            item.Quote = null;
            item.CloudStatus = "Запускаем расшифровку…";
            await start(id);
            item.CloudStatus = "Запись в очереди.";
        });
    }

    internal Task PollAsync(Recording item, Func<string, Task<CloudJob>> poll,
        Func<string, Task<CloudDocument>> download)
    {
        if (item.JobId is not { } id) return Task.CompletedTask;
        return RunAsync(item, async () =>
        {
            var job = await poll(id);
            // Состояние priced без суммы ещё не даёт пользователю цены
            // для подтверждения. Сбрасываем старое предложение, но сохраняем
            // JobId для следующего опроса. Нулевая цена допустима.
            item.Quote = job is { State: "priced", PriceKopecks: not null } ? job : null;
            switch (job.State)
            {
                case "done":
                    library.Accept(item, await download(id));
                    break;
                case "failed":
                case "cancelled":
                    item.JobId = null;
                    library.Save();
                    item.CloudStatus = job.Message ?? "Облачная расшифровка не завершена.";
                    break;
                case "priced":
                    item.CloudStatus = item.Quote == null
                        ? "Стоимость пока недоступна. Проверим ещё раз."
                        : "Ожидает подтверждения стоимости";
                    break;
                default:
                    item.CloudStatus = job.Message;
                    break;
            }
        });
    }
}
