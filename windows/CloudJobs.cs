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
// загрузки и сообщения живут только до смены задания или аккаунта. После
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

    internal bool ReadyToStart { get; set; }
    internal TranscriptionDictionary? PendingStart { get => Current?.PendingStart; set => Link.PendingStart = value; }

    internal void ClearCloudStatus()
    {
        ReadyToStart = false;
        cloudStatus = null;
        // К моменту завершения задания кабинет мог обновить название,
        // длительность и значок облака и у невыбранной строки.
        PropertyChanged?.Invoke(this, new(null));
    }
}

// Все продолжения работают в диспетчере окна. Синхронизация, обработка на
// ПК и облако делят блокировку конкретной записи. Сетевой запрос по одной
// записи не мешает загружать другие и запускать их обработку.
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
        var snapshot = new TranscriptionDictionary(library.Preferences);
        return RunAsync(item, async () =>
        {
            item.CloudStatus = "Отправляем аудио…";
            item.JobId = await upload();
            item.PendingStart = snapshot;
            library.Save();
            item.CloudStatus = "Проверяем состояние обработки…";
        });
    }

    internal Task PollAsync(Recording item, Func<string, Task<CloudJob>> poll,
        Func<string, Task<CloudDocument>> download, Func<string, TranscriptionDictionary, Task> start,
        bool resume = false)
    {
        if (item.JobId is not { } id) return Task.CompletedTask;
        var owner = item.AccountId;
        return RunAsync(item, async () =>
        {
            // Только явный запуск может возобновить старое или отклонённое
            // задание. При обновлении статуса одного JobId недостаточно.
            var snapshot = resume && item.ReadyToStart ? new TranscriptionDictionary(library.Preferences) : null;
            var job = await poll(id);
            if (item.AccountId != owner || item.JobId != id || job.JobId != id) return;
            item.ReadyToStart = false;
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
                    if (job.PriceKopecks == null)
                    {
                        item.CloudStatus = "Задание ещё не готово. Проверим ещё раз.";
                        break;
                    }
                    var dictionary = snapshot ?? item.PendingStart;
                    if (dictionary == null || item.Removed)
                    {
                        item.ReadyToStart = true;
                        item.CloudStatus = "Можно запустить в облаке";
                        break;
                    }
                    // Снимаем намерение на диске до отправки. Даже при обрыве
                    // связи следующий опрос только прочитает состояние задания.
                    item.PendingStart = null;
                    library.Save();
                    item.CloudStatus = "Запускаем расшифровку…";
                    await start(id, dictionary);
                    item.CloudStatus = "Запись в очереди.";
                    break;
                default:
                    item.CloudStatus = job.Message;
                    break;
            }
        });
    }
}
