using System.Collections.ObjectModel;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Audio2TXT;

internal sealed record Cue(int Start, int End, string? Speaker, string Text)
{
    [JsonIgnore] public string Time => TimeSpan.FromMilliseconds(Start).ToString(@"hh\:mm\:ss");
}

internal sealed partial record Transcript(Dictionary<string, string> Speakers, List<Cue> Cues)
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
    bool Audio, Guid? LocalId, double? RecordedAt = null, bool? NeedsRecordedAt = null,
    double? TrashedAt = null, int? DocumentVersion = null, bool? HasTranscript = null,
    string? RecordingSource = null, string? TranscriptionJobId = null);

internal sealed record DocumentPayload(string Title, int Duration, Transcript? Document,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? RecordedAt,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? TrashedAt = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Edited = null);
internal sealed record UploadPayload(string Name, long Size, string Fingerprint, bool Speakers,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? RecordedAt);

// Кэш переживает выход и удаление в кабинете. Старый индекс может
// содержать несколько привязок, у новых записей владелец один.
internal sealed class CabinetCopy
{
    public TextHistory History { get; set; } = new();
    public bool? HasTranscript { get; set; }
    public int? Duration { get; set; }
    public string? RecordingSource { get; set; }
    public Transcript? Cabinet { get; set; }
    public string? ServerId { get; set; }
    public int? ServerVersion { get; set; }
    public int? DocumentVersion { get; set; }
    public string? ServerTitle { get; set; }
    public double? TrashedAt { get; set; }
    public RecordChange? Pending { get; set; }
    public bool CloudAudio { get; set; }
    public bool CloudDeleted { get; set; }
    public string? JobId { get; set; }
    // У старых заданий намерения нет. Обычный опрос не должен их оплачивать.
    public TranscriptionDictionary? PendingStart { get; set; }
    public string? StartCard { get; set; }
    public bool? StartPreview { get; set; }
}

internal sealed partial class Recording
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
    // Локальному оригиналу нужен свой владелец, независимо от того,
    // успел ли этот ПК хоть раз передать текст. AccountScope продолжает
    // обозначать копию из кабинета для расчёта даты и хранения звука.
    public string? LocalOwner { get; set; }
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
    [JsonIgnore] public string? JobId
    {
        get => Current?.JobId;
        set
        {
            Link.JobId = value;
            Link.PendingStart = null;
            Link.StartCard = null;
            Link.StartPreview = null;
            ClearCloudStatus();
        }
    }
    public bool VisibleFor(string? owner)
    {
        if ((AccountScope ?? LocalOwner) is { } bound) return owner == bound;
        // Старые индексы допускали отправку одного файла в несколько
        // кабинетов. Новым аккаунтам эти записи не принадлежат.
        return Links.Count == 0 || (owner != null && Links.ContainsKey(owner));
    }

    // Восстановление относится только к переносу текущего аккаунта.
    internal bool SharedTrash => Pending?.TrashChanged == true || Current?.TrashedAt != null;

    // До подтверждения сервером нельзя уничтожать единственную звуковую
    // дорожку: пока ПК не был в сети, запись могли восстановить с телефона.
    internal bool AwaitingTrashSync => Links.Values.Any(link => link.Pending != null ||
        link.TrashedAt != null && link.ServerId != null && !link.CloudDeleted);
    public void Detach()
    {
        // Кабинет успел окончательно удалить запись, пока ПК был без сети.
        // Отправить PATCH уже некуда. Сохраняем несогласованные изменения
        // на ПК и снимаем срок очистки для единственной копии правки.
        if (Pending is { } change)
        {
            if (change.Document != null || change.Title != null)
            {
                if (change.Document != null)
                {
                    Local = change.Document;
                    LocalEdited = change.Manual;
                    Cabinet = change.Document;
                    Link.DocumentVersion = change.Manual ? 1 : 0;
                    History.Conflict = false;
                    History.Disputed = null;
                }
                if (change.Title != null) Title = change.Title;
                Removed = false;
                Expires = null;
            }
            Pending = null;
        }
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
    // Без привязки к кабинету источник известен только у местного
    // оригинала. Для чужой старой карточки не придумываем устройство.
    internal string? SourceLabel => (Current?.RecordingSource ?? (AccountScope == null ? "Windows" : null)) switch
    {
        "macOS" => "Mac", "iOS" => "iPhone", var source => source
    };
    [JsonIgnore] public string CloudMark => ServerId is null ? "" : HasServerText ? "☁" : "\uE753";
    [JsonIgnore] public bool CloudReady => HasServerText;
    [JsonIgnore] public string CloudHint => ServerId == null ? "" : HasServerText ?
        "Расшифровка в кабинете" : "Карточка в кабинете, расшифровки пока нет";
    [JsonIgnore] public bool HasTranscript => Working != null;
    [JsonIgnore] public string Subtitle => (Created is { } date ? $"{date.ToLocalTime():dd.MM.yyyy HH:mm}  ·  " : "")
        + TimeSpan.FromMilliseconds(Duration).ToString(@"hh\:mm\:ss");
    [JsonIgnore] public string State => LocalStatus ?? (ReadyToStart && HasTranscript ? null : CloudStatus) ?? (History.Conflict ? "Сравните правки" :
        History.Preview != null ? "Новый вариант" : HasTranscript ? "Готово" : Current?.RecordingSource ?? "Аудио");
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

internal sealed partial class Settings
{
    public bool HideStart { get; set; }
    public bool SeenStart { get; set; }
    public bool ExportNames { get; set; } = true;
    public bool ExportTimes { get; set; }
    public bool Speakers { get; set; } = true;
    public bool InstallUpdates { get; set; }
    public bool CheckUpdates { get; set; } = true;
    public DateTimeOffset? LastUpdateCheck { get; set; }
    public string Theme { get; set; } = "Системная";
    public int TextSize { get; set; } = 15;
    public int Retention { get; set; } = 365;
    // Обе настройки локальны. Они не входят в синхронизацию профиля.
    public bool SendUsage { get; set; } = true;
    public DateOnly UsageDay { get; set; }
    public bool MeetingDetection { get; set; } = true;
    public bool Dictation { get; set; }
    public bool HoldToDictate { get; set; } = true;
    public bool SmartFormatting { get; set; } = true;
    public int DictationUnloadMinutes { get; set; } = 1;
    public string? BadgeScreen { get; set; }
    public int BadgeRight { get; set; } = 12;
    public int BadgeTop { get; set; } = 12;
    // Координаты двух окон относятся к мониторам этого компьютера.
    // Храним их независимо, вне синхронизируемых настроек кабинета.
    public string? CaptureScreen { get; set; }
    public int CaptureRight { get; set; } = 12;
    public int CaptureTop { get; set; } = 12;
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
            // Удаляем устаревшие поля только в снимках запуска. Сама
            // расшифровка может содержать слово hints или персональные имена.
            bool rewriteIndex = false;
            foreach (var row in rows.EnumerateArray())
            {
                static bool LegacyStart(JsonElement link) =>
                    link.TryGetProperty("pendingStart", out var start) && start.ValueKind == JsonValueKind.Object &&
                    start.TryGetProperty("hints", out _);
                rewriteIndex |= row.TryGetProperty("links", out var links)
                    ? links.EnumerateObject().Any(link => LegacyStart(link.Value))
                    : LegacyStart(row);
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
                if (recording.AccountScope == null && recording.LocalOwner == null && recording.Links.Count == 1)
                    recording.LocalOwner = recording.Links.Keys.Single();
                Items.Add(recording);
            }
            if (rewriteIndex) Save();
        }
        var settingsPath = Path.Combine(Root, "settings.json");
        Preferences = new Settings();
        if (File.Exists(settingsPath))
        {
            // System.Text.Json пропускает поля старого формата. Только при
            // их наличии атомарно заменяем файл, включая неактивные профили.
            using var settings = JsonDocument.Parse(File.ReadAllBytes(settingsPath));
            var rootSettings = settings.RootElement;
            Preferences = rootSettings.Deserialize<Settings>(Json)!;
            if (rootSettings.TryGetProperty("dictationHints", out _) ||
                (rootSettings.TryGetProperty("dictionaries", out var profiles) &&
                 profiles.EnumerateObject().Any(profile => profile.Value.TryGetProperty("hints", out _) ||
                    (profile.Value.TryGetProperty("baseline", out var baseline) && baseline.ValueKind == JsonValueKind.Object &&
                     baseline.TryGetProperty("hints", out _)))))
                Write(settingsPath, Preferences);
        }
        // Установщик записывает только явный отказ. Применяем его до
        // создания главного окна и первого события открытия. Сначала
        // сохраняем настройку, чтобы сбой не включил статистику при повторе.
        var disableUsage = Path.Combine(Root, "disable-usage.once");
        if (File.Exists(disableUsage))
        {
            Preferences.SendUsage = false;
            try
            {
                Write(Path.Combine(Root, "settings.json"), Preferences);
                File.Delete(disableUsage);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                // При недоступной записи отказ остаётся в памяти и на диске
                // в виде маркера. Повторим сохранение при следующем запуске.
            }
        }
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
        Preferences.SwitchPreferences(owner);
        if (Preferences.SwitchDictionary(owner)) SaveSettings();
        bool assigned = false;
        foreach (var recording in Items)
        {
            // До первого входа новые локальные записи доступны на устройстве.
            // Привязываем их до первого сетевого запроса, даже если сеть
            // недоступна. Последующий вход под другим именем не перенесёт их.
            if (owner != null && recording.LocalOwner == null && recording.AccountScope == null &&
                recording.Links.Count == 0)
            {
                recording.LocalOwner = owner;
                assigned = true;
            }
            if (recording.AccountId != owner)
            {
                recording.AccountId = owner;
                recording.ClearCloudStatus();
            }
        }
        if (assigned) Save();
    }

    public void Add(Recording item)
    {
        item.AccountId = account;
        if (item.AccountScope == null) item.LocalOwner ??= account;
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
            Created = DateTimeOffset.Now, LocalOwner = account,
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
    public void SaveSettings()
    {
        Preferences.RememberPreferences();
        Write(Path.Combine(Root, "settings.json"), Preferences);
    }

    public string SaveText(Recording item, string content)
    {
        // Проводник читает файл только при вставке, в том числе после выхода
        // из приложения. Храним его рядом с записью в отдельной служебной
        // папке, чтобы одноимённые встречи не перезаписывали друг друга.
        var folder = Directory.CreateDirectory(Path.Combine(Folder(item), "Clipboard")).FullName;
        var path = Path.Combine(folder, TranscriptExport.FileName(item.Title, "txt"));
        var temporary = Path.Combine(folder, "export.tmp");
        File.WriteAllText(temporary, content);
        File.Move(temporary, path, overwrite: true);

        // После переименования убираем старую копию только после успешной
        // записи новой. Открытый в стороннем редакторе TXT может быть занят
        // до следующего копирования, но новый файл уже можно вставлять.
        foreach (var previous in Directory.EnumerateFiles(folder, "*.txt"))
        {
            if (string.Equals(previous, path, StringComparison.OrdinalIgnoreCase)) continue;
            try { File.Delete(previous); }
            catch (IOException) { }
        }
        return path;
    }

    public void SetRemoved(Recording item, bool removed)
    {
        var before = (item.Removed, item.Expires, item.Pending);
        if (!removed && item.Expires <= DateTimeOffset.Now)
        {
            if (item.AwaitingTrashSync)
                throw new InvalidOperationException("Сначала синхронизируйте корзину с кабинетом.");
            RemoveForever(item);
            throw new InvalidOperationException("Срок восстановления записи истёк.");
        }
        // Из корзины также принимаем изменения через обычную ленту.
        // Восстановление не должно вызывать полную загрузку библиотеки.
        item.Removed = removed;
        var now = DateTimeOffset.Now;
        item.Expires = removed ? now.AddDays(7) : null;
        // Таймер выбирает момент обмена. Сама команда сохраняется и при
        // ручном режиме. Для старой локальной корзины без переноса в кабинет
        // не создаём команду восстановления при первом открытии.
        if (item.CanQueueChanges && (removed || item.SharedTrash))
            item.Pending = (item.Pending ?? new()) with
            {
                TrashChanged = true,
                TrashedAt = removed ? (now - DateTimeOffset.UnixEpoch).TotalSeconds : null
            };
        try { Save(); }
        catch { (item.Removed, item.Expires, item.Pending) = before; throw; }
    }

    public void RemoveForever(Recording item)
    {
        // Commit a minimal tombstone first, without keeping any transcript.
        // Leave the previous object intact until the index write succeeds.
        int index = Items.IndexOf(item);
        var stub = new Recording { Id = item.Id, Removed = true, Purged = true, AccountScope = item.AccountScope, LocalOwner = item.LocalOwner };
        foreach (var (key, copy) in item.Links)
            if (copy.ServerId != null || copy.JobId != null)
                stub.Links[key] = new()
                {
                    ServerId = copy.ServerId, JobId = copy.JobId, ServerVersion = copy.ServerVersion,
                    // Файлы на ПК удаляем сразу. Для офлайн-корзины остаётся
                    // только команда переноса без названия и текста.
                    Pending = copy.Pending is { TrashChanged: true } pending
                        ? new(TrashChanged: true, TrashedAt: pending.TrashedAt) : null
                };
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
                else if (item.Expires <= now && !item.AwaitingTrashSync) RemoveForever(item);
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
