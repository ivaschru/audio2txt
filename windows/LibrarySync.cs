namespace Audio2TXT;

internal sealed record CloudAccount(string AccessToken, string AccountId, string Email, DateTimeOffset Expires);
internal sealed record CloudDocument(CloudEntry Entry, Transcript? Document,
    Transcript? Original = null, Transcript? Preview = null);

internal interface IRecordingCards
{
    Task<CloudEntry> SaveCardAsync(Recording item, CloudAccount account);
}

// Старый сервер возвращает только entries. Отличаем это от пустой порции
// изменений, где тоже есть курсор и признак продолжения.
internal sealed record LibraryPage(List<CloudEntry> Entries, List<string>? RemovedIds = null,
    string? NextCursor = null, bool? HasMore = null, bool? Reset = null, bool? SupportsRecordingCards = null);

internal interface ILibraryCloud
{
    Task<LibraryPage> EntriesAsync(CloudAccount account, string query);
    Task<CloudEntry> SetRecordedAtAsync(string id, double recordedAt, CloudAccount account);
    Task<CloudDocument> DocumentAsync(string id, CloudAccount account);
}

internal sealed partial class Library
{
    private string? cardsOwner;

    // Возможность отправлять метаданные узнаём из первого успешного
    // чтения ленты. В этом же цикле создаём карточки, не повторяя PATCH
    // по записям, которые уже получили 422 или конфликт версии.
    internal async Task PushCardsAsync(IRecordCloud cloud, CloudAccount current, Func<bool> active, HashSet<Guid> busy)
    {
        if (cardsOwner != current.AccountId || cloud is not IRecordingCards) return;
        var errors = new List<string>();
        foreach (var item in Items.ToArray())
        {
            if (!active() || account != current.AccountId) break;
            if (item.LocalOwner != account || item.AccountScope != null || item.Removed || item.CloudDeleted ||
                item.HasTranscript || item.ServerId != null || item.CloudProcessing || Audio(item) == null ||
                !busy.Add(item.Id)) continue;
            try { await SaveCardAsync(cloud, item, current); }
            catch (CloudHttpException ex) when ((int)ex.Status == 422) { errors.Add(item.Title + " — " + ex.Message); }
            finally { busy.Remove(item.Id); }
        }
        if (errors.Count != 0) throw new InvalidDataException(string.Join("\n", errors));
    }

    internal async Task SaveCardAsync(IRecordCloud cloud, Recording item, CloudAccount current)
    {
        var title = item.Title;
        var entry = await ((IRecordingCards)cloud).SaveCardAsync(item, current);
        var document = entry.HasTranscript == false ? new CloudDocument(entry, null) : await cloud.DocumentAsync(entry.Id, current);
        if (account != current.AccountId || item.Purged) return;
        if (item.Title != title) item.Pending = (item.Pending ?? new()) with { Title = item.Title };
        Apply(item, document);
        Save();
    }

    // Одинаковое применение документа из очереди, после ручного PUT
    // и при чтении ленты. Локальная расшифровка остаётся отдельной копией.
    private static void Apply(Recording item, CloudDocument value, string? completedJob = null)
    {
        var entry = value.Entry;
        item.ApplyRecordedAt(entry);
        var old = item.Editable;
        var machine = item.DocumentVersion == 0;
        // В обычной ленте может ещё оставаться preview предыдущего задания.
        // Снимаем только соответствующее задание с готовым результатом.
        bool completed = item.JobId != null && (item.JobId == completedJob ||
            value.Document != null && (item.JobId == entry.Id || item.JobId == entry.TranscriptionJobId));
        item.AcceptMetadata(entry);
        var history = item.History;
        history.Original ??= value.Original?.Editable(false) ?? (machine && item.DocumentVersion > 0 ? old : null);
        if (value.Preview != null) history.Preview = value.Preview.Editable(false);
        if (value.Document != null && old != null && item.Pending?.Document == null &&
            !old.Submitted(entry.Duration).Matches(value.Document.Editable(item.DocumentVersion > 0)))
        {
            if (completed && value.Preview == null || item.Cabinet == null && item.LocalEdited)
            {
                // Сервер без preview вернул новый текст после распознавания.
                // Держим обе версии до явного выбора автора.
                item.Pending = (item.Pending ?? new()) with { Document = old, Manual = true };
                history.Conflict = true;
                history.Disputed = null;
            }
            else history.Previous ??= old;
        }
        item.Cabinet = value.Document;
        if (completed) { item.Transcribed = DateTimeOffset.Now; item.JobId = null; }
    }

    public void Accept(Recording item, CloudDocument document, string? completedJob = null)
    {
        if (item.Purged || item.Removed && item.Pending?.TrashChanged != true) return;
        Apply(item, document, completedJob);
        Save();
    }

    public async Task<bool> PullAsync(ILibraryCloud cloud, CloudAccount current,
        Func<bool> active, IReadOnlySet<Guid> busy)
    {
        var owner = current.AccountId;
        bool Running() => account == owner && active();
        var key = cloud is IRecordingCards ? "cards:" + owner : owner;
        var previous = cursors.GetValueOrDefault(key);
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
            if (cloud is IRecordingCards && after == null) query = query.Replace("?sync=1", "?sync=1&cards=1");
            var page = await cloud.EntriesAsync(current, query);
            if (!Running()) return false;
            if (cloud is IRecordingCards) cardsOwner = page.SupportsRecordingCards == true ? owner : null;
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
                ?? (entry.TranscriptionJobId is string job ? linked.GetValueOrDefault(job) : null)
                ?? (entry.LocalId is Guid id ? local.GetValueOrDefault(id) : null);
            if (row?.Purged == true || row?.Pending != null) continue;
            if (row != null && busy.Contains(row.Id)) return false;
            if (row?.MissingDate(entry) is double date)
            {
                entry = await cloud.SetRecordedAtAsync(entry.Id, date, current);
                if (!Running()) return false;
            }
            // Изменение даты и доступности аудио не требует повторного
            // скачивания всех реплик уже известной версии.
            var cached = row is not null && row.ServerId == entry.Id &&
                row.DocumentVersion == (entry.DocumentVersion ?? entry.Version) && row.Cabinet != null;
            var document = entry.HasTranscript == false ? new CloudDocument(entry, null) :
                cached && row!.ServerVersion == entry.Version ? null : await cloud.DocumentAsync(entry.Id, current);
            pending.Add((row, entry, document));
        }

        if (!Running() || cursors.GetValueOrDefault(key) != previous) return false;
        // Отсутствие в порции изменений означает, что запись не менялась.
        // Только полный снимок разрешает сверять по отсутствию в списке.
        var missing = linked.Where(pair => pair.Value.ServerId == pair.Key && !pair.Value.Purged &&
            (full ? !entries.ContainsKey(pair.Key) : removed.Contains(pair.Key))).Select(pair => pair.Value).ToArray();
        if (missing.Any(row => busy.Contains(row.Id)) ||
            pending.Any(update => update.Row != null && busy.Contains(update.Row.Id))) return false;

        // С этой точки нет await. Все привязки и курсор попадают в один
        // снимок даже при первой синхронизации с большим кабинетом.
        foreach (var row in missing) row.Detach();
        foreach (var (row, entry, document) in pending)
        {
            // Во время загрузки следующей страницы пользователь мог уже
            // изменить название или перенести запись в корзину.
            if (row?.Pending != null || row?.Purged == true) continue;
            if (document == null)
            {
                row!.ApplyRecordedAt(entry);
                row.AcceptMetadata(entry);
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
        if (cursor == null) cursors.Remove(key); else cursors[key] = cursor;
        try { Save(); }
        catch
        {
            if (previous == null) cursors.Remove(key); else cursors[key] = previous;
            throw;
        }
        return true;
    }
}
