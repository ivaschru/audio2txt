using System.Text.Json.Serialization;

namespace Audio2TXT;

// В запрос попадают только изменённые поля. Явный null восстанавливает
// запись, а отсутствие ключа trashedAt оставляет корзину как есть.
internal sealed record RecordChange(string? Title = null, Transcript? Document = null,
    bool TrashChanged = false, double? TrashedAt = null)
{
    internal Dictionary<string, object?> Patch(int version)
    {
        var fields = new Dictionary<string, object?> { ["version"] = version };
        if (Title != null) fields["title"] = Title;
        if (Document != null) fields["document"] = Document;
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
        if (AccountId != null && (ServerId != null || JobId != null))
            Pending = (Pending ?? new()) with { Document = document };
    }

    internal void AcceptMetadata(CloudEntry entry)
    {
        ServerId = entry.Id;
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
        return !doc.Cues.SequenceEqual(remote.Document.Cues) || doc.Speakers.Count != remote.Document.Speakers.Count ||
            doc.Speakers.Any(x => remote.Document.Speakers.GetValueOrDefault(x.Key) != x.Value);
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
        foreach (var item in Items.Where(x => x.VisibleFor(current.AccountId)).ToArray())
        {
            if (account != current.AccountId || !active()) break;
            var change = item.Pending;
            var create = item.ServerId == null && item.Local != null && item.AccountScope == null &&
                item.LocalOwner == current.AccountId &&
                !item.CloudDeleted && (!item.Removed || change?.TrashChanged == true);
            if ((!create && (change == null || item.ServerId == null)) || item.JobId != null ||
                !busy.Add(item.Id)) continue;
            try
            {
                CloudEntry? entry;
                if (create) entry = await cloud.SaveAsync(item, current);
                else
                {
                    var id = item.ServerId!;
                    entry = item.ServerVersion is int version
                        ? await cloud.PatchAsync(id, change!.Patch(version), current) : null;
                    if (entry == null)
                    {
                        // При 409 проверяем каждое затронутое поле. На сервере
                        // могли только изменить заголовок во время правки текста.
                        var remote = await cloud.DocumentAsync(id, current);
                        if (!active() || account != current.AccountId) break;
                        if (item.Conflicts(change!, remote))
                        {
                            // Вместо бесконечного повтора старого PATCH оставляем
                            // локальный вариант отдельной строкой этого аккаунта.
                            // Основная строка снова принимает изменения кабинета.
                            // Копию не загружаем обратно как новую расшифровку.
                            if (ReferenceEquals(item.Pending, change) && !item.Purged)
                            {
                                Items.Insert(0, new Recording
                                {
                                    AccountId = account, AccountScope = account,
                                    Title = item.Title + " (локальная версия)",
                                    Local = change!.Document ?? item.Local ?? item.Cabinet,
                                    Created = item.Created, Duration = item.Duration,
                                    Transcribed = item.Transcribed
                                });
                                item.Pending = null;
                                // Команда удаления могла идти вместе с правкой
                                // текста. В основной строке отражаем состояние
                                // корзины с сервера, даже если там не удаляли.
                                if (change.TrashChanged) { item.Removed = false; item.Expires = null; }
                                Apply(item, remote);
                                Save();
                            }
                            conflicts++;
                            continue;
                        }
                        entry = await cloud.PatchAsync(id, change!.Patch(remote.Entry.Version), current);
                        if (entry == null) { conflicts++; continue; }
                    }
                }
                // Пока HTTP-запрос выполнялся, пользователь мог снова
                // переименовать запись. Подтверждаем только отправленную правку.
                if (account != current.AccountId) break;
                if (ReferenceEquals(item.Pending, change)) item.Pending = null;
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
                if (!cached) item.Cabinet = null;
                Save();
                if (cached || !active()) continue;
                var saved = await cloud.DocumentAsync(entry.Id, current);
                if (account != current.AccountId) break;
                Apply(item, saved);
                Save();
            }
            finally { busy.Remove(item.Id); }
        }
        return conflicts;
    }
}
