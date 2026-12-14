using System.Collections.ObjectModel;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Audio2TXT;

internal sealed record Cue(int Start, int End, string? Speaker, string Text)
{
    [JsonIgnore] public string Time => TimeSpan.FromMilliseconds(Start).ToString(@"hh\:mm\:ss");
}

internal sealed record Transcript(Dictionary<string, string> Speakers, List<Cue> Cues)
{
    // Use the decoded number of samples, not the last utterance. Callers
    // use this number for trailing silence, cloud sync and the player.
    [System.Text.Json.Serialization.JsonPropertyName("duration_ms")]
    public int DurationMs { get; init; }

    public string SpeakerName(Cue cue) =>
        cue.Speaker is { Length: > 0 } key ? Speakers.GetValueOrDefault(key, key) : "";
}

// В старом API Created — время загрузки. Уточнить дату можно только на
// серверах, которые явно запрашивают её через NeedsRecordedAt.
internal sealed record CloudEntry(string Id, string Title, int Duration, double Created, int Version,
    bool Audio, Guid? LocalId, double? RecordedAt = null, bool? NeedsRecordedAt = null);

internal sealed record DocumentPayload(string Title, int Duration, Transcript? Document,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? RecordedAt);
internal sealed record UploadPayload(string Name, long Size, string Fingerprint, bool Speakers,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? RecordedAt);

// The text cache must survive logout and remote deletion. A recording
// imported on this PC can have an independent link for each signed-in user.
internal sealed class CabinetCopy
{
    public Transcript? Cabinet { get; set; }
    public string? ServerId { get; set; }
    public int? ServerVersion { get; set; }
    public bool CloudAudio { get; set; }
    public bool CloudDeleted { get; set; }
    public string? JobId { get; set; }
}

internal sealed class Recording
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Title { get; set; } = "";
    // Старый индекс может не содержать дату. Текущее время назначаем
    // при записи или импорте, чтобы чтение индекса не подменяло её.
    public DateTimeOffset? Created { get; set; }
    public double? CabinetRecordedAt { get; set; }

    // Копия из кабинета остаётся копией даже после локальной расшифровки.
    // Имя файла для этого не годится: на исходном ПК тоже можно заново
    // скачать Cabinet.mp3 после очистки локальной звуковой дорожки.
    private bool FromCabinet => AccountScope != null;
    internal double? RecordedAt => FromCabinet ? CabinetRecordedAt : (Created - DateTimeOffset.UnixEpoch)?.TotalSeconds;
    internal double? MissingDate(CloudEntry entry) =>
        !FromCabinet && entry.NeedsRecordedAt == true && entry.RecordedAt == null ? RecordedAt : null;

    internal void ApplyRecordedAt(CloudEntry entry)
    {
        if (!FromCabinet || entry.RecordedAt is not double date) return;
        CabinetRecordedAt = date;
        Created = DateTimeOffset.UnixEpoch.AddSeconds(date);
    }

    public string? AudioName { get; set; }
    public int Duration { get; set; }
    public DateTimeOffset? Transcribed { get; set; }
    public Transcript? Local { get; set; }
    public string? AccountScope { get; set; }
    public Dictionary<string, CabinetCopy> Links { get; set; } = [];
    [JsonIgnore] public string? AccountId { get; set; }
    private CabinetCopy? Current => (AccountId ?? AccountScope) is string id ? Links.GetValueOrDefault(id) : null;
    private CabinetCopy Link
    {
        get
        {
            var owner = AccountId ?? AccountScope ?? throw new InvalidOperationException("Войдите в Audio2TXT.");
            return Links.TryGetValue(owner, out var copy) ? copy : Links[owner] = new();
        }
    }
    [JsonIgnore] public Transcript? Cabinet { get => Current?.Cabinet; set => Link.Cabinet = value; }
    [JsonIgnore] public string? ServerId { get => Current?.ServerId; set => Link.ServerId = value; }
    [JsonIgnore] public int? ServerVersion { get => Current?.ServerVersion; set => Link.ServerVersion = value; }
    [JsonIgnore] public bool CloudAudio { get => Current?.CloudAudio == true; set => Link.CloudAudio = value; }
    [JsonIgnore] public bool CloudDeleted { get => Current?.CloudDeleted == true; set => Link.CloudDeleted = value; }
    [JsonIgnore] public string? JobId { get => Current?.JobId; set => Link.JobId = value; }
    public bool VisibleFor(string? owner) => AccountScope == null || owner == null || owner == AccountScope;
    public void Detach()
    {
        // A missing server copy never authorizes deleting a downloaded one.
        ServerId = null;
        // Сохраняем версию с кэшем: ручное деление остаётся и после
        // удаления серверной копии. При синхронизации сверяется и ServerId.
        CloudDeleted = true;
        CloudAudio = false;
    }
    public bool Removed { get; set; }
    public bool Purged { get; set; }
    public DateTimeOffset? Expires { get; set; }
    [JsonIgnore] public string TrashLabel => $"{Title}  ·  до {Expires:dd.MM.yyyy HH:mm}";
    [JsonIgnore] public string CloudMark => ServerId is null ? "" : "☁";
    [JsonIgnore] public bool HasTranscript => Local is not null || Cabinet is not null;
    [JsonIgnore] public string Subtitle => (Created is { } date ? $"{date.ToLocalTime():dd.MM.yyyy HH:mm}  ·  " : "")
        + TimeSpan.FromMilliseconds(Duration).ToString(@"hh\:mm\:ss");
    [JsonIgnore] public string State => JobId is not null ? "Обработка в облаке" : HasTranscript ? "Готово" : "Аудио";
}

// Скрытое окно не синхронизирует библиотеку. Сброс расписания позволяет
// при возвращении проверить её сразу, даже если двух минут ещё не прошло.
internal sealed class AutoSyncSchedule
{
    private DateTimeOffset next;

    public bool TryStart(DateTimeOffset now, bool enabledAndVisible, bool busy)
    {
        if (!enabledAndVisible) { next = default; return false; }
        if (busy || now < next) return false;
        next = now.AddMinutes(2);
        return true;
    }
}

internal sealed class Settings
{
    public bool HideStart { get; set; }
    public bool SeenStart { get; set; }
    public bool ExportNames { get; set; } = true;
    public bool ExportTimes { get; set; }
    public bool Speakers { get; set; } = true;
    public bool CheckUpdates { get; set; } = true;
    public DateTimeOffset? LastUpdateCheck { get; set; }
    public string Theme { get; set; } = "Системная";
    public int TextSize { get; set; } = 15;
    public int Retention { get; set; }
    public bool MeetingDetection { get; set; } = true;
    public bool Dictation { get; set; }
    public string DictationHints { get; set; } = "";
    public string DictationSpelling { get; set; } = "";
    public bool HoldToDictate { get; set; } = true;
    public bool InsertAsYouGo { get; set; }
    public int DictationUnloadMinutes { get; set; } = 1;
    public string? BadgeScreen { get; set; }
    public int BadgeRight { get; set; } = 12;
    public int BadgeTop { get; set; } = 12;
    public string DictationKey { get; set; } = "F8";
    public HashSet<string> AutoSyncAccounts { get; set; } = [];
}

internal sealed partial class Library
{
    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        // OAuth and upload payloads use anonymous types, which have getters
        // only. Ignore just our UI properties, or POST/PUT silently send {}.
        IgnoreReadOnlyProperties = false
    };
    public string Root { get; }
    public string EngineDirectory => Path.Combine(Root, "Models-v1");
    public ObservableCollection<Recording> Items { get; }
    public Settings Preferences { get; }
    // Курсор принадлежит конкретной копии библиотеки. Сохраняем его вместе
    // с расшифровками в одном атомарно заменяемом файле. Возврат к резервной
    // копии автоматически вернёт и точку продолжения каждого кабинета.
    private Dictionary<string, string> cursors = [];
    private string Index => Path.Combine(Root, "library.json");

    public Library(string root)
    {
        Root = Directory.CreateDirectory(root).FullName;
        Items = [];
        if (File.Exists(Index))
        {
            using var index = JsonDocument.Parse(File.ReadAllBytes(Index));
            // У прежних версий в корне был массив. Он остаётся доступен
            // без конвертации, первый запрос получит полный снимок.
            var rows = index.RootElement;
            if (rows.ValueKind == JsonValueKind.Object)
            {
                cursors = rows.GetProperty("cursors").Deserialize<Dictionary<string, string>>(Json)!;
                rows = rows.GetProperty("items");
            }
            foreach (var row in rows.EnumerateArray())
            {
                var recording = row.Deserialize<Recording>(Json)!;
                // 0.1.0 stored a single link on the recording itself. Preserve
                // its owner, job, cached document and pending-delete flags.
                if (!row.TryGetProperty("links", out _) && row.TryGetProperty("accountId", out var owner)
                    && owner.GetString() is string account)
                {
                    recording.Links[account] = row.Deserialize<CabinetCopy>(Json)!;
                    if (recording.Local == null && (recording.AudioName is null or "Cabinet.mp3"))
                        recording.AccountScope = account;
                    recording.Purged = recording.Removed && recording.AudioName == null &&
                        recording.Local == null && recording.Links[account].Cabinet == null;
                }
                Items.Add(recording);
            }
        }
        Preferences = Read<Settings>(Path.Combine(Root, "settings.json")) ?? new Settings();
    }

    private static T? Read<T>(string path) where T : class =>
        File.Exists(path) ? JsonSerializer.Deserialize<T>(File.ReadAllText(path), Json) : null;

    // Replace the index from the same directory. A failed/interrupted write
    // leaves the previous index usable, and all audio stays in item folders.
    internal static void Write<T>(string path, T data)
    {
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(data, Json));
        File.Move(temporary, path, overwrite: true);
    }

    public string Folder(Recording item) => Path.Combine(Root, "Recordings", item.Id.ToString("N"));
    public string? Audio(Recording item) => item.AudioName is { } name && Path.GetFileName(name) == name
        && File.Exists(Path.Combine(Folder(item), name)) ? Path.Combine(Folder(item), name) : null;

    private string? account;
    public void SwitchAccount(string? owner)
    {
        account = owner;
        foreach (var recording in Items) recording.AccountId = owner;
    }

    public void Add(Recording item)
    {
        item.AccountId = account;
        Items.Insert(0, item);
        try { Save(); }
        catch { Items.Remove(item); throw; }
    }

    public async Task<Recording> ImportAsync(string source)
    {
        // Some recorders save CAF in a file named .m4a. Preserve original
        // bytes and use the container signature for our own copy.
        string extension = Path.GetExtension(source).ToLowerInvariant();
        using (var file = File.OpenRead(source))
        {
            byte[] magic = new byte[4];
            if (file.Read(magic) == 4 && magic.AsSpan().SequenceEqual("caff"u8)) extension = ".caf";
        }
        var item = new Recording
        {
            Created = DateTimeOffset.Now,
            Title = Path.GetFileNameWithoutExtension(source),
            AudioName = "audio" + extension
        };
        var folder = Directory.CreateDirectory(Folder(item)).FullName;
        try
        {
            await Task.Run(() => File.Copy(source, Path.Combine(folder, item.AudioName)));
            Add(item);
            return item;
        }
        catch
        {
            Directory.Delete(folder, recursive: true);
            throw;
        }
    }

    public void Save() => Write(Index, new { items = Items, cursors });
    public void SaveSettings() => Write(Path.Combine(Root, "settings.json"), Preferences);

    public string SaveText(Recording item, string content)
    {
        // Only copy the path once the complete UTF-8 snapshot has replaced
        // the previous export. This also works for a text-only cloud item.
        string folder = Directory.CreateDirectory(Folder(item)).FullName;
        var path = Path.Combine(folder, "Расшифровка.txt");
        File.WriteAllText(path + ".tmp", content);
        File.Move(path + ".tmp", path, true);
        return path;
    }

    public void SetRemoved(Recording item, bool removed)
    {
        var before = (item.Removed, item.Expires);
        if (!removed && item.Expires <= DateTimeOffset.Now)
        {
            RemoveForever(item);
            throw new InvalidOperationException("Срок восстановления записи истёк.");
        }
        // Пока запись лежала в корзине, её обновления пропускались. Сверяем
        // затронутые кабинеты при следующем открытии, включая удаление с сервера.
        if (!removed)
            foreach (var owner in item.Links.Keys) cursors.Remove(owner);
        item.Removed = removed;
        item.Expires = removed ? DateTimeOffset.Now.AddDays(7) : null;
        try { Save(); }
        catch { (item.Removed, item.Expires) = before; throw; }
    }

    public void RemoveForever(Recording item)
    {
        // Commit a minimal tombstone first, without keeping any transcript.
        // Leave the previous object intact until the index write succeeds.
        int index = Items.IndexOf(item);
        var stub = new Recording { Id = item.Id, Removed = true, Purged = true, AccountScope = item.AccountScope };
        foreach (var (key, copy) in item.Links)
            if (copy.ServerId != null || copy.JobId != null)
                stub.Links[key] = new() { ServerId = copy.ServerId, JobId = copy.JobId };
        stub.AccountId = account;
        Items[index] = stub;
        try { Save(); }
        catch { Items[index] = item; throw; }
        CleanStub(stub);
    }

    private void CleanStub(Recording stub)
    {
        if (Directory.Exists(Folder(stub))) Directory.Delete(Folder(stub), recursive: true);
        if (stub.Links.Count == 0) { Items.Remove(stub); Save(); }
    }

    public void ExpireAudio(Func<Recording, bool>? inUse = null)
    {
        // A pre-upgrade trash entry has no expiry. Its seven-day grace
        // period starts on upgrade, never on the file creation date.
        var now = DateTimeOffset.Now;
        bool dirty = false;
        foreach (var item in Items.ToArray())
        {
            if (inUse?.Invoke(item) == true) continue;
            if (item.Purged) { if (Directory.Exists(Folder(item)) || item.Links.Count == 0) CleanStub(item); continue; }
            if (item.Removed)
            {
                if (!item.Expires.HasValue) { item.Expires = now.AddDays(7); dirty = true; }
                else if (item.Expires <= now) RemoveForever(item);
                continue;
            }
            if (Preferences.Retention <= 0 || item.AccountScope != null || item.AudioName is null or "Cabinet.mp3" ||
                item.Links.Values.Any(link => link.JobId != null) ||
                !(item.Local?.Cues.Count > 0 || item.Links.Values.Any(link => link.Cabinet?.Cues.Count > 0))) continue;
            if (!item.Transcribed.HasValue) { item.Transcribed = now; dirty = true; continue; }
            if (item.Transcribed.Value.AddDays(Preferences.Retention) > now) continue;
            foreach (var name in new[] { item.AudioName, "Microphone.wav", "System.wav" })
                if (Path.GetFileName(name) == name && Directory.Exists(Folder(item))) File.Delete(Path.Combine(Folder(item), name));
            item.AudioName = null;
            dirty = true;
        }
        if (dirty) Save();
    }
}
