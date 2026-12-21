using System.ComponentModel;
using System.Text.Json.Serialization;

namespace Audio2TXT;

internal sealed record CloudJob(string JobId, string State, string? Message, long? PriceKopecks,
    long? ShortageKopecks = null, int? QueuePosition = null, double? FinishSeconds = null,
    int? DurationMs = null, int? ProgressPercent = null)
{
    [JsonPropertyName("shortage_kopecks")] public long? ShortageSnake { init => ShortageKopecks = value; }
    [JsonPropertyName("queue_position")] public int? QueueSnake { init => QueuePosition = value; }
    [JsonPropertyName("finish_seconds")] public double? FinishSnake { init => FinishSeconds = value; }
    [JsonPropertyName("duration_ms")] public int? DurationSnake { init => DurationMs = value; }
    [JsonPropertyName("progress_percent")] public int? ProgressSnake { init => ProgressPercent = value; }

    internal string Progress()
    {
        if (State == "running" && !string.IsNullOrEmpty(Message) && (ProgressPercent != null || Message.Contains('%')))
            return Message;
        string text = string.IsNullOrEmpty(Message) ? "Расшифровываем в облаке…" : Message;
        if (State == "queued" && QueuePosition != null) text += $" · место {QueuePosition}";
        if (FinishSeconds is double seconds)
            return text + (DurationMs == null ? " · до проверки файла " : " · до готовности ") + Estimate(seconds);
        return State switch
        {
            "queued" => text + " · уточняем время ожидания",
            "running" => text + " · уточняем время обработки",
            _ => text
        };
    }

    private static string Estimate(double seconds)
    {
        if (seconds < 5) return "меньше 5 с";
        if (seconds <= 55) return $"около {Math.Ceiling(seconds / 5) * 5} с";
        var m = (int)Math.Ceiling(seconds / 60);
        if (m < 60) return $"около {m} мин";
        return $"около {m / 60} ч" + (m % 60 == 0 ? "" : $" {m % 60} мин");
    }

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
            PropertyChanged?.Invoke(this, new(nameof(IsRecognizing)));
            PropertyChanged?.Invoke(this, new(nameof(CloudStatus)));
            PropertyChanged?.Invoke(this, new(nameof(Activity)));
            PropertyChanged?.Invoke(this, new(nameof(State)));
        }
    }

    // Идентификатор оставляем и при нехватке денег, чтобы повторный клик
    // не загружал звук заново. Ожидание решения не занимает запись.
    internal bool CloudProcessing => Uploading || JobId != null && !ReadyToStart;
    internal bool Uploading { get; set; }
    internal string? StartCard => Current?.StartCard;
    internal bool StartPreview => Current?.StartPreview ?? false;
    internal void RememberStart(TranscriptionDictionary snapshot)
    {
        PendingStart = snapshot;
        Link.StartCard = ServerId;
        Link.StartPreview = HasServerText;
    }

    internal long? RequiredKopecks { get; set; }
    internal long? MissingKopecks { get; set; }
    internal bool ReadyToStart { get; set; }
    internal TranscriptionDictionary? PendingStart { get => Current?.PendingStart; set => Link.PendingStart = value; }

    internal void ClearCloudStatus()
    {
        ReadyToStart = false;
        RequiredKopecks = null;
        MissingKopecks = null;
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
            // Предыдущая ошибка локальной модели больше не описывает
            // выполняемую операцию. При отказе загрузки показываем её причину.
            item.LocalStatus = null;
            item.Uploading = true;
            item.CloudStatus = "Загрузка записи…";
            refresh(item);
            try { item.JobId = await upload(); }
            finally { item.Uploading = false; }
            item.RememberStart(snapshot);
            library.Save();
            item.CloudStatus = "Проверяем состояние обработки…";
        });
    }

    internal Task PollAsync(Recording item, Func<string, Task<CloudJob>> poll,
        Func<string, Task<CloudDocument>> download, Func<string, TranscriptionDictionary, Task> start,
        bool resume = false, Func<string, string, bool, Task>? link = null)
    {
        if (item.JobId is not { } id) return Task.CompletedTask;
        var owner = item.AccountId;
        return RunAsync(item, async () =>
        {
            // Только явный запуск может возобновить старое или отклонённое
            // задание. При обновлении статуса одного JobId недостаточно.
            var snapshot = resume && item.ReadyToStart ? new TranscriptionDictionary(library.Preferences) : null;
            if (resume) item.LocalStatus = null;
            var job = await poll(id);
            if (item.AccountId != owner || item.JobId != id || job.JobId != id) return;
            item.ReadyToStart = false;
            switch (job.State)
            {
                case "done":
                    var result = await download(id);
                    if (item.AccountId != owner || item.JobId != id) return;
                    if (result.Document == null && result.Preview == null)
                    {
                        item.CloudStatus = "Ждём публикации текста…";
                        break;
                    }
                    library.Accept(item, result, completedJob: id);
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
                    item.RequiredKopecks = job.PriceKopecks;
                    if (job.ShortageKopecks > 0)
                    {
                        item.PendingStart = null;
                        item.MissingKopecks = job.ShortageKopecks;
                        item.ReadyToStart = true;
                        item.CloudStatus = $"Не хватает {job.ShortageKopecks / 100m:0.00} ₽. Пополните баланс и повторите запуск.";
                        library.Save();
                        break;
                    }
                    if (job.ShortageKopecks == 0 || snapshot != null) item.MissingKopecks = null;
                    var dictionary = snapshot ?? item.PendingStart;
                    if (dictionary == null || item.Removed)
                    {
                        item.ReadyToStart = true;
                        item.CloudStatus = item.MissingKopecks != null ? "Пополните баланс и повторите запуск." :
                            $"Можно запустить в облаке за {job.PriceKopecks / 100m:0.00} ₽";
                        break;
                    }
                    // Привязка воспроизводима. При потере её ответа
                    // повторяем только привязку, сохраняя исходный выбор.
                    if (snapshot != null) { item.RememberStart(snapshot); library.Save(); }
                    if (link != null && item.StartCard is { } card && card != id)
                    {
                        try { await link(card, id, item.StartPreview); }
                        catch (CloudHttpException ex) when ((int)ex.Status is 404 or 409)
                        {
                            item.PendingStart = null;
                            item.ReadyToStart = true;
                            library.Save();
                            throw;
                        }
                        if (item.AccountId != owner || item.JobId != id) return;
                    }
                    // Снимаем намерение на диске до отправки. Даже при обрыве
                    // связи следующий опрос только прочитает состояние задания.
                    item.PendingStart = null;
                    library.Save();
                    item.CloudStatus = "Запускаем расшифровку…";
                    try { await start(id, dictionary); }
                    catch (CloudHttpException ex) when (ex.BalanceRejected)
                    {
                        item.ReadyToStart = true;
                        item.MissingKopecks = 0; // Точная сумма не пришла, не показываем её как нулевую.
                        item.CloudStatus = "Недостаточно средств. Пополните баланс и повторите запуск.";
                        break;
                    }
                    item.CloudStatus = "Запись в очереди.";
                    break;
                default:
                    item.MissingKopecks = null;
                    item.CloudStatus = job.Progress();
                    break;
            }
        });
    }
}
