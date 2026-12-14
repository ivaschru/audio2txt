namespace Audio2TXT;

internal sealed record CloudAccount(string AccessToken, string AccountId, string Email, DateTimeOffset Expires);
internal sealed record CloudDocument(CloudEntry Entry, Transcript Document);

// Старый сервер возвращает только entries. Отличаем это от пустой порции
// изменений, где тоже есть курсор и признак продолжения.
internal sealed record LibraryPage(List<CloudEntry> Entries, List<string>? RemovedIds = null,
    string? NextCursor = null, bool? HasMore = null, bool? Reset = null);

internal interface ILibraryCloud
{
    Task<LibraryPage> EntriesAsync(CloudAccount account, string query);
    Task<CloudEntry> SetRecordedAtAsync(string id, double recordedAt, CloudAccount account);
    Task<CloudDocument> DocumentAsync(string id, CloudAccount account);
}

internal sealed partial class Library
{
    // Одинаковое применение документа из очереди, после ручного PUT
    // и при чтении ленты. Локальная расшифровка остаётся отдельной копией.
    private static void Apply(Recording item, CloudDocument value)
    {
        var entry = value.Entry;
        item.ApplyRecordedAt(entry);
        if (item.AccountScope != null) item.Title = entry.Title;
        if (item.JobId == entry.Id) { item.Transcribed = DateTimeOffset.Now; item.JobId = null; }
        item.ServerId = entry.Id;
        item.ServerVersion = entry.Version;
        item.Cabinet = value.Document;
        item.CloudAudio = entry.Audio;
        item.CloudDeleted = false;
        item.Duration = Math.Max(item.Duration, entry.Duration);
    }

    public void Accept(Recording item, CloudDocument document)
    {
        if (item.Removed) return;
        Apply(item, document);
        Save();
    }

    public async Task<bool> PullAsync(ILibraryCloud cloud, CloudAccount current,
        Func<bool> active, IReadOnlySet<Guid> busy)
    {
        var owner = current.AccountId;
        bool Running() => account == owner && active();
        var previous = cursors.GetValueOrDefault(owner);
        var cursor = previous;
        bool full = false;
        string? after = null;
        var entries = new Dictionary<string, CloudEntry>();
        var removed = new HashSet<string>();

        // Сначала собираем только метаданные. Если пока листали журнал
        // запись удалили или изменили повторно, нужен только последний ответ.
        // Старая версия не запрашивается и не может оборвать проход из-за 404.
        while (true)
        {
            if (!Running()) return false;
            var query = after != null ? "?after=" + Uri.EscapeDataString(after)
                : cursor == null ? "?sync=1" : "?sync=1&cursor=" + Uri.EscapeDataString(cursor);
            var page = await cloud.EntriesAsync(current, query);
            if (page is { NextCursor: null, HasMore: null, Reset: null, RemovedIds: null })
            {
                // На запрос sync=1 старый сервер уже выдал первую страницу.
                // При откате сервера в середине прохода начинаем сверку с неё.
                if (after == null)
                {
                    entries.Clear();
                    removed.Clear();
                    full = true;
                    cursor = null;
                }
                if (page.Entries.Count == 0) break;
                foreach (var entry in page.Entries) entries[entry.Id] = entry;
                after = page.Entries[^1].Id;
                continue;
            }

            // При частичном ответе невозможно установить, что снимок полон.
            // Не удаляем локальные связи и не подтверждаем неполную страницу.
            if (string.IsNullOrEmpty(page.NextCursor) || page.HasMore == null || page.Reset == null ||
                page.RemovedIds == null || (page.HasMore.Value && page.NextCursor == cursor))
                throw new InvalidDataException("Сервер не вернул продолжение синхронизации.");
            if (page.Reset.Value)
            {
                full = true;
                entries.Clear();
                removed.Clear();
            }
            foreach (var entry in page.Entries)
            {
                removed.Remove(entry.Id);
                entries[entry.Id] = entry;
            }
            foreach (var id in page.RemovedIds)
            {
                entries.Remove(id);
                removed.Add(id);
            }
            cursor = page.NextCursor;
            if (!page.HasMore.Value) break;
        }

        if (!Running()) return false;
        if (!full && entries.Count == 0 && removed.Count == 0 && cursor == previous) return true;

        // Не ищем каждую из тысяч строк линейным перебором всей библиотеки.
        // Сначала выбираем владельца и серверную связь, затем локальный UUID.
        var linked = new Dictionary<string, Recording>();
        var local = new Dictionary<Guid, Recording>();
        foreach (var row in Items.Where(x => x.VisibleFor(owner)))
        {
            if (row.ServerId != null) linked[row.ServerId] = row;
            if (row.JobId != null) linked[row.JobId] = row;
            local[row.Id] = row;
        }

        // Пропуск занятой записи не должен поглотить изменение. Отложим
        // подтверждение до следующего прохода, как и при разрыве связи.
        var pending = new List<(Recording? Row, CloudEntry Entry, CloudDocument? Document)>();
        foreach (var listed in entries.Values)
        {
            if (!Running()) return false;
            var entry = listed;
            var row = linked.GetValueOrDefault(entry.Id)
                ?? (entry.LocalId is Guid id ? local.GetValueOrDefault(id) : null);
            if (row?.Removed == true) continue;
            if (row != null && busy.Contains(row.Id)) return false;
            if (row?.MissingDate(entry) is double date)
            {
                entry = await cloud.SetRecordedAtAsync(entry.Id, date, current);
                if (!Running()) return false;
            }
            // Изменение даты и доступности аудио не требует повторного
            // скачивания всех реплик уже известной версии.
            var cached = row?.ServerId == entry.Id && row?.ServerVersion == entry.Version && row.Cabinet != null;
            var document = cached ? null : await cloud.DocumentAsync(entry.Id, current);
            pending.Add((row, entry, document));
        }

        if (!Running() || cursors.GetValueOrDefault(owner) != previous) return false;
        // Отсутствие в порции изменений означает, что запись не менялась.
        // Только полный снимок разрешает сверять по отсутствию в списке.
        var missing = linked.Where(pair => pair.Value.ServerId == pair.Key && !pair.Value.Removed &&
            (full ? !entries.ContainsKey(pair.Key) : removed.Contains(pair.Key))).Select(pair => pair.Value).ToArray();
        if (missing.Any(row => busy.Contains(row.Id)) ||
            pending.Any(update => update.Row != null && busy.Contains(update.Row.Id))) return false;

        // С этой точки нет await. Все привязки и курсор попадают в один
        // снимок даже при первой синхронизации с большим кабинетом.
        foreach (var row in missing) row.Detach();
        foreach (var (row, entry, document) in pending)
        {
            if (row?.Removed == true) continue;
            if (document == null)
            {
                row!.ApplyRecordedAt(entry);
                // Заголовок облачной копии может меняться без правок текста.
                // Сохраняем собственное имя записи, импортированной на этом ПК.
                if (row.AccountScope != null) row.Title = entry.Title;
                row.Duration = Math.Max(row.Duration, entry.Duration);
                row.CloudAudio = entry.Audio;
            }
            else if (row != null) Apply(row, document);
            else
            {
                var copy = new Recording { AccountId = owner, AccountScope = owner,
                    Created = DateTimeOffset.UnixEpoch.AddSeconds(entry.Created) };
                Apply(copy, document);
                Items.Add(copy);
            }
        }
        // При ошибке записи следующая попытка повторит изменения. Уже
        // принятые документы будут узнаны по серверному ID и версии.
        if (cursor == null) cursors.Remove(owner); else cursors[owner] = cursor;
        try { Save(); }
        catch
        {
            if (previous == null) cursors.Remove(owner); else cursors[owner] = previous;
            throw;
        }
        return true;
    }
}
