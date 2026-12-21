using System.Text.Json.Serialization;

namespace Audio2TXT;

// В запрос попадают только изменённые поля. Явный null восстанавливает
// запись, а отсутствие ключа trashedAt оставляет корзину как есть.
internal sealed record RecordChange(string? Title = null, Transcript? Document = null,
    bool TrashChanged = false, double? TrashedAt = null, bool Manual = false)
{
    internal Dictionary<string, object?> Patch(int version, int? duration = null)
    {
        var fields = new Dictionary<string, object?> { ["version"] = version };
        if (Title != null) fields["title"] = Title;
        if (Document != null)
        {
            fields["document"] = Document.Submitted(duration);
            if (Manual) fields["edited"] = true;
        }
        if (TrashChanged) fields["trashedAt"] = TrashedAt;
        return fields;
    }
}

internal sealed partial class Recording
{
    [JsonIgnore] public RecordChange? Pending
    {
        get => Current?.Pending;
        set { if (value != null || Current != null) Link.Pending = value; }
    }

    // Версия записи меняется и при переименовании. Только версия документа
    // определяет наличие ручной правки и необходимость загрузки текста.
    internal int? DocumentVersion => Current?.DocumentVersion ?? ServerVersion;

    // После удаления в кабинете и для локального варианта конфликта нет
    // адресата PATCH. Оставляем их переименование и корзину только на ПК.
    internal bool CanQueueChanges => AccountId != null && (ServerId != null || JobId != null ||
        Local != null && AccountScope == null && LocalOwner == AccountId && !CloudDeleted);

    internal void Rename(string title)
    {
        if (title == Title) return;
        Title = title;
        if (CanQueueChanges)
            Pending = (Pending ?? new()) with { Title = title };
    }

    internal void SetLocalText(Transcript document)
    {
        Local = document;
        LocalEdited = false;
        if (AccountId != null && (ServerId != null || JobId != null))
            Pending = (Pending ?? new()) with { Document = document, Manual = false };
    }

    internal void AcceptMetadata(CloudEntry entry)
    {
        // При первом связывании переезжают только снимки оригинала
        // этого ПК. Чужой кэш другого аккаунта сюда не попадает.
        if (ServerId == null && LocalOwner == AccountId && AccountScope == null)
        {
            Link.History.Original ??= DeviceHistory.Original;
            Link.History.Preview ??= DeviceHistory.Preview;
            Link.History.Previous ??= DeviceHistory.Previous;
        }
        ServerId = entry.Id;
        Link.HasTranscript = entry.HasTranscript;
        Link.Duration = entry.Duration;
        Link.RecordingSource = entry.RecordingSource ?? Link.RecordingSource;
        ServerVersion = entry.Version;
        Link.DocumentVersion = entry.DocumentVersion ?? entry.Version;
        Link.ServerTitle = entry.Title;
        if (Pending?.Title == null) Title = entry.Title;
        CloudAudio = entry.Audio;
        CloudDeleted = false;
        Duration = Math.Max(Duration, entry.Duration);
        // Старую локальную корзину не восстанавливаем из-за отсутствия
        // метки на сервере. Обратный переход применяем после общей корзины.
        if (Pending?.TrashChanged != true && (entry.TrashedAt != null || Link.TrashedAt != null))
        {
            Removed = entry.TrashedAt != null;
            Expires = entry.TrashedAt is double at ? DateTimeOffset.UnixEpoch.AddSeconds(at).AddDays(7) : null;
        }
        Link.TrashedAt = entry.TrashedAt;
    }

    internal bool Conflicts(RecordChange change, CloudDocument remote)
    {
        var entry = remote.Entry;
        if (change.Title != null && change.Title != entry.Title && Link.ServerTitle != entry.Title) return true;
        if (change.TrashChanged && (change.TrashedAt == null) != (entry.TrashedAt == null) &&
            (Link.TrashedAt == null) != (entry.TrashedAt == null)) return true;
        // При потере ответа сервер мог уже принять ровно этот текст.
        if (change.Document is not { } doc || DocumentVersion == (entry.DocumentVersion ?? entry.Version))
            return false;
        return remote.Document != null && !doc.Submitted(entry.Duration).Matches(remote.Document);
    }
}

internal interface IRecordCloud : ILibraryCloud
{
    Task<CloudEntry> SaveAsync(Recording item, CloudAccount account);
    Task<CloudEntry?> PatchAsync(string id, Dictionary<string, object?> changes, CloudAccount account);
}

internal sealed partial class Library
{
    public async Task<int> PushChangesAsync(IRecordCloud cloud, CloudAccount current,
        Func<bool> active, HashSet<Guid> busy)
    {
        int conflicts = 0;
        var errors = new List<string>();
        foreach (var item in Items.Where(x => x.VisibleFor(current.AccountId)).ToArray())
        {
            if (account != current.AccountId || !active()) break;
            var snapshot = item.Pending;
            var change = snapshot;
            // Пробелы в процессе набора и нерешённый конфликт остаются
            // на ПК. Название и корзину можно отправить независимо.
            bool hold = item.History.Conflict || item.Working?.Empty >= 0;
            if (hold && change != null) change = change.Title == null && !change.TrashChanged ? null :
                change with { Document = null, Manual = false };
            var create = !hold && item.ServerId == null && item.Working != null && item.AccountScope == null &&
                item.LocalOwner == current.AccountId &&
                !item.CloudDeleted && (!item.Removed || change?.TrashChanged == true);
            if ((!create && (change == null || item.ServerId == null)) || item.CloudProcessing ||
                !busy.Add(item.Id)) continue;
            try
            {
                CloudEntry? entry;
                if (create)
                {
                    var sent = item.Working;
                    var title = item.Title;
                    entry = await cloud.SaveAsync(item, current);
                    if (account != current.AccountId) break;
                    // Первый PUT мог пересечься с набором до получения ID.
                    // Новые правки должны уехать уже через PATCH.
                    if (sent != item.Working || title != item.Title)
                        item.Pending = new(title != item.Title ? item.Title : null,
                            sent != item.Working ? item.Working : null, Manual: item.Manual);
                }
                else
                {
                    var id = item.ServerId!;
                    entry = item.ServerVersion is int version
                        ? await cloud.PatchAsync(id, change!.Patch(version, item.CardDuration), current) : null;
                    if (entry == null)
                    {
                        // При 409 проверяем каждое затронутое поле. На сервере
                        // могли только изменить заголовок во время правки текста.
                        var remote = await cloud.DocumentAsync(id, current);
                        if (!active() || account != current.AccountId) break;
                        if (!ReferenceEquals(item.Pending, snapshot) || item.Purged) continue;
                        var meta = change! with { Document = null };
                        bool metadataConflict = item.Conflicts(meta, remote);
                        if (!metadataConflict && change is { Manual: true, Document: { } draft } && remote.Document != null &&
                            item.DocumentVersion != (remote.Entry.DocumentVersion ?? remote.Entry.Version))
                        {
                            var theirs = remote.Document.Editable((remote.Entry.DocumentVersion ?? remote.Entry.Version) > 0);
                            var basis = item.Cabinet?.Editable(item.DocumentVersion > 0);
                            var (merged, disputed) = basis == null ? (draft, draft.Submitted().Matches(theirs) ? new List<int>() : null)
                                : Transcript.Merge(basis, draft, theirs);
                            change = change with { Document = merged };
                            item.Pending = snapshot = change;
                            Apply(item, remote);
                            item.History.Disputed = disputed;
                            item.History.Conflict = disputed is not { Count: 0 };
                            Save();
                            if (item.History.Conflict) { conflicts++; continue; }
                        }
                        if (item.Conflicts(change!, remote))
                        {
                            // Вместо бесконечного повтора старого PATCH оставляем
                            // локальный вариант отдельной строкой этого аккаунта.
                            // Основная строка снова принимает изменения кабинета.
                            // Копию не загружаем обратно как новую расшифровку.
                            if (ReferenceEquals(item.Pending, snapshot) && !item.Purged)
                            {
                                Items.Insert(0, new Recording
                                {
                                    AccountId = account, AccountScope = account,
                                    Title = item.Title + " (локальная версия)",
                                    Local = snapshot!.Document ?? item.Working,
                                    LocalEdited = item.Manual,
                                    Created = item.Created, Duration = item.Duration,
                                    Transcribed = item.Transcribed
                                });
                                item.Pending = null;
                                // Команда удаления могла идти вместе с правкой
                                // текста. В основной строке отражаем состояние
                                // корзины с сервера, даже если там не удаляли.
                                if (change!.TrashChanged) { item.Removed = false; item.Expires = null; }
                                Apply(item, remote);
                                Save();
                            }
                            conflicts++;
                            continue;
                        }
                        entry = await cloud.PatchAsync(id, change!.Patch(remote.Entry.Version, remote.Entry.Duration), current);
                        if (entry == null) { conflicts++; continue; }
                    }
                }
                // Пока HTTP-запрос выполнялся, пользователь мог снова
                // переименовать запись. Подтверждаем только отправленную правку.
                if (account != current.AccountId) break;
                if (ReferenceEquals(item.Pending, snapshot))
                    item.Pending = hold && snapshot?.Document != null ? new(Document: snapshot.Document, Manual: snapshot.Manual) : null;
                if (item.Purged)
                {
                    item.ServerVersion = entry.Version;
                    Save();
                    continue;
                }

                // Закрепляем ответ PUT/PATCH до следующего сетевого вызова.
                // Если получение текста оборвётся, PullAsync догрузит его
                // по ID. Не запускаем повторную отправку принятой записи.
                bool cached = item.ServerId == entry.Id && item.Cabinet != null &&
                    item.DocumentVersion == (entry.DocumentVersion ?? entry.Version);
                item.AcceptMetadata(entry);
                // После PATCH текст уже подтверждён сервером. Если GET
                // прервётся, в библиотеке должна остаться эта версия, а
                // не исходный локальный документ до редактирования.
                if (!cached) item.Cabinet = !create ? change?.Document?.Submitted(entry.Duration) : null;
                Save();
                if (cached || entry.HasTranscript == false || !active()) continue;
                var saved = await cloud.DocumentAsync(entry.Id, current);
                if (account != current.AccountId) break;
                Apply(item, saved);
                Save();
            }
            catch (CloudHttpException ex) when ((int)ex.Status == 422)
            {
                // Отказ валидации относится только к одной записи.
                errors.Add(item.Title + " — " + ex.Message);
            }
            finally { busy.Remove(item.Id); }
        }
        if (errors.Count > 0) throw new InvalidDataException(string.Join("\n", errors));
        return conflicts;
    }
}
