using Audio2TXT;
using System.Text.Json;

// Два независимых каталога имитируют два ПК. В тесте нет аудиосервера,
// чтение звука при синхронизации было бы ошибкой.
internal sealed class AccountSyncCheck : IRecordCloud, IPreferenceCloud, IDictionaryCloud
{
    private DictionaryRevision dictionary = new(1, "");
    private PreferenceRevision preferences = new(2, "dark", "large", false, false, false);
    private CloudEntry entry = new("id", "с телефона", 100, 1, 0, false, null, DocumentVersion: 0);
    private Transcript document = new(new(), [new(0, 100, null, "первый")]);
    private bool race = true;
    private bool interruptRead;
    private bool raceTheme;
    private bool expired;
    private int creates;
    private static void Check(bool success, string reason)
    {
        if (!success) throw new InvalidDataException(reason);
    }

    public Task<LibraryPage> EntriesAsync(CloudAccount account, string query) =>
        Task.FromResult(new LibraryPage(expired ? [] : [entry], [], "version-" + entry.Version, false, true));
    public Task<CloudEntry> SetRecordedAtAsync(string id, double recordedAt, CloudAccount account) =>
        throw new InvalidOperationException();
    public Task<CloudDocument> DocumentAsync(string id, CloudAccount account)
    {
        if (interruptRead)
        {
            interruptRead = false;
            throw new System.Net.Http.HttpRequestException("offline");
        }
        return Task.FromResult(new CloudDocument(entry, document));
    }
    public Task<CloudEntry> SaveAsync(Recording item, CloudAccount account)
    {
        creates++;
        var payload = JsonSerializer.SerializeToElement(new DocumentPayload(item.Title, item.Duration,
            item.Local, item.RecordedAt, item.Pending?.TrashedAt), Library.Json);
        Check(!payload.TryGetProperty("audio", out _) && !payload.TryGetProperty("dictionary", out _), "text payload");
        document = item.Local!;
        entry = entry with { Title = item.Title, LocalId = item.Id, TrashedAt = item.Pending?.TrashedAt };
        return Task.FromResult(entry);
    }
    public Task<CloudEntry?> PatchAsync(string id, Dictionary<string, object?> changes, CloudAccount account)
    {
        if (entry.Version != (int)changes["version"]!) return Task.FromResult<CloudEntry?>(null);
        if (changes.TryGetValue("title", out var title)) entry = entry with { Title = (string)title! };
        if (changes.TryGetValue("trashedAt", out var stamp)) entry = entry with { TrashedAt = (double?)stamp };
        if (changes.TryGetValue("document", out var text))
        {
            document = (Transcript)text!;
            entry = entry with { DocumentVersion = entry.DocumentVersion + 1 };
        }
        Check(!changes.ContainsKey("audio"), "audio must stay local");
        entry = entry with { Version = entry.Version + 1 };
        return Task.FromResult<CloudEntry?>(entry);
    }

    public Task<DictionaryRevision> ReadDictionaryAsync(CloudAccount account) => Task.FromResult(dictionary);
    public Task<(DictionaryRevision Current, bool Conflict)> SaveDictionaryAsync(CloudAccount account, DictionaryRevision input)
    {
        if (race)
        {
            race = false;
            dictionary = dictionary with { Revision = 2, Spelling = "ФИПО = Fippo" };
        }
        if (dictionary.Revision != input.Revision) return Task.FromResult((dictionary, true));
        dictionary = input with { Revision = input.Revision + 1 };
        return Task.FromResult((dictionary, false));
    }
    public Task<PreferenceRevision> ReadPreferencesAsync(CloudAccount account) => Task.FromResult(preferences);
    public Task<(PreferenceRevision Current, bool Conflict)> SavePreferencesAsync(CloudAccount account, Dictionary<string, object> changes)
    {
        if (raceTheme)
        {
            raceTheme = false;
            preferences = preferences with { Revision = preferences.Revision + 1, Theme = "system" };
            return Task.FromResult((preferences, true));
        }
        Check(changes.Count == 2 && changes.ContainsKey("exportTimes"), "only local changes");
        preferences = preferences with { Revision = preferences.Revision + 1, ExportTimes = (bool)changes["exportTimes"] };
        return Task.FromResult((preferences, false));
    }

    public static async Task Run(string root)
    {
        var legacy = Path.Combine(root, "legacy");
        Directory.CreateDirectory(legacy);
        var file = Path.Combine(legacy, "settings.json");
        File.WriteAllText(file, """
            {"dictationHints":"старое","dictationSpelling":"мак = Mac",
             "dictionaries":{"user":{"hints":"имя","baseline":{"revision":3,"spelling":"а = б","hints":"имя"}}}}
            """);
        var migrated = new Library(legacy);
        Check(!File.ReadAllText(file).Contains("hints", StringComparison.OrdinalIgnoreCase) &&
            migrated.Preferences.DictationSpelling == "мак = Mac" &&
            migrated.Preferences.Dictionaries["user"].Baseline is { Revision: 3, Spelling: "а = б" }, "dictionary migration");
        var remote = new AccountSyncCheck();
        var user = new CloudAccount("", "first", "", DateTimeOffset.MaxValue);
        var a = new Library(root);
        var b = new Library(Path.Combine(root, "b"));
        a.Preferences.DictationSpelling = "пк = ПК";
        a.Preferences.DictationBuiltinsEnabled = false;
        a.SwitchAccount(user.AccountId);
        b.SwitchAccount(user.AccountId);
        await a.SyncDictionaryAsync(remote, user, () => true);
        Check(remote.dictionary is { Spelling: "ФИПО = Fippo\nпк = ПК", BuiltinsEnabled: false }, "dictionary merge after conflict");
        await b.SyncDictionaryAsync(remote, user, () => true);
        Check(b.Preferences.ActiveDictionary.Spelling == remote.dictionary.Spelling &&
            !b.Preferences.ActiveDictionary.BuiltinsEnabled, "dictionary pull without local recordings");
        var restarted = new Library(root);
        restarted.SwitchAccount(user.AccountId);
        Check(restarted.Preferences.ActiveDictionary is { BuiltinsEnabled: false, Baseline.BuiltinsEnabled: false },
            "dictionary switch and baseline after restart");

        // Удаление последнего правила на одном ПК должно дойти до другого,
        // в том числе если тот ещё хранит старую общую ревизию.
        b.Preferences.ActiveDictionary.Spelling = "";
        await b.SyncDictionaryAsync(remote, user, () => true);
        await a.SyncDictionaryAsync(remote, user, () => true);
        Check(a.Preferences.ActiveDictionary is { BuiltinsEnabled: false, Spelling: "" }, "remove starter");
        a.Preferences.ActiveDictionary.Spelling = "фипо = Свой вариант";
        await a.SyncDictionaryAsync(remote, user, () => true);
        await b.SyncDictionaryAsync(remote, user, () => true);
        Check(b.Preferences.ActiveDictionary is { BuiltinsEnabled: false, Spelling: "фипо = Свой вариант" },
            "editable spelling");
        await a.SyncPreferencesAsync(remote, user, () => true);
        Check(a.Preferences is { Theme: "Тёмная", TextSize: 18, Speakers: false, ExportNames: false }, "preferences pull");
        a.Preferences.ExportTimes = true;
        remote.preferences = remote.preferences with { Revision = 3, Theme = "light" };
        await a.SyncPreferencesAsync(remote, user, () => true);
        Check(remote.preferences.ExportTimes && a.Preferences.Theme == "Светлая", "preferences merge");
        a.SwitchAccount("other");
        Check(a.Preferences.ActiveDictionary.Spelling == "фипо = Fippo" && a.Preferences.Theme == "Системная", "account isolation");
        a.SwitchAccount(user.AccountId);
        Check(a.Preferences.ActiveDictionary.Spelling == remote.dictionary.Spelling && a.Preferences.Theme == "Светлая", "account restore");

        remote.raceTheme = true;
        a.Preferences.Theme = "Тёмная";
        a.Preferences.ExportTimes = false;
        Check(await a.SyncPreferencesAsync(remote, user, () => true) && a.Preferences.Theme == "Системная" &&
            remote.preferences.Theme == "system" && !remote.preferences.ExportTimes, "409 skips conflicting theme only");

        async Task Read(Library lib) => Check(await lib.PullAsync(remote, user, () => true, new HashSet<Guid>()), "pull");
        Task<int> Send(Library lib) => lib.PushChangesAsync(remote, user, () => true, []);
        foreach (var lib in new[] { a, b })
        {
            // Оба клиента обмениваются изменениями по кнопке. Только
            // отдельная проверка первой отправки ниже включает таймер.
            Check(!lib.Preferences.AutoSyncAccounts.Contains(user.AccountId), "manual sync by default");
            lib.SaveSettings();
            await Read(lib);
        }
        a.Items.Single().Rename("с ПК");
        a.Save();
        a = new Library(root);
        a.SwitchAccount(user.AccountId);
        b.Items.Single().SetLocalText(new(new(), [new(0, 100, null, "второй")]));
        Check(await Send(b) == 0 && await Send(a) == 0 && remote.entry.Title == "с ПК" &&
            a.Items.Single().Cabinet!.Cues.Single().Text == "второй", "offline rename with remote edit");
        await Read(b);
        var row = a.Items.Single();
        a.SetRemoved(row, true);
        Check(row.Pending?.TrashChanged == true && remote.entry.TrashedAt == null, "manual delete waits for sync");
        Check(await Send(a) == 0 && remote.entry.TrashedAt != null, "soft delete");
        await Read(b);
        Check(b.Items.Single().Removed && b.Items.Single().Expires == row.Expires, "trash propagated");
        b.SetRemoved(b.Items.Single(), false);
        var payload = JsonSerializer.SerializeToElement(b.Items.Single().Pending!.Patch(remote.entry.Version), Library.Json);
        Check(payload.GetProperty("trashedAt").ValueKind == JsonValueKind.Null && await Send(b) == 0, "restore null");
        await Read(a);
        Check(!row.Removed && row.DocumentVersion == 1, "restore preserves document version");
        row.Rename("снова");
        b.Items.Single().Rename("иначе");
        Check(await Send(b) == 0 && await Send(a) == 1, "simultaneous title conflict");
        await Read(a);
        Check(row.Title == "иначе" && row.Pending == null && remote.entry.Title == "иначе" &&
            a.Items.Any(x => x.Title == "снова (локальная версия)" && x.Local != null), "both titles retained");
        Check(await Send(a) == 0 && remote.creates == 0, "conflict does not repeat");

        // Локальная правка в корзине переживает простой и не затирает
        // правку на телефоне. Телефон также успел восстановить запись.
        b.Items.Single().SetLocalText(new(new(), [new(0, 100, null, "телефон")]));
        await Send(b);
        row.SetLocalText(new(new(), [new(0, 100, null, "компьютер")]));
        a.SetRemoved(row, true);
        row.Expires = DateTimeOffset.UtcNow.AddDays(-1);
        a.ExpireAudio();
        Check(a.Items.Contains(row) && row.Pending?.Document != null, "pending trash survives maintenance");
        Check(await Send(a) == 1 && !row.Removed && row.Expires == null && row.Cabinet!.Cues[0].Text == "телефон" &&
            a.Items.Any(x => x.ServerId == null && x.Local?.Cues[0].Text == "компьютер"), "preserve both documents");
        Check(await Send(a) == 0, "document conflict handled once");

        var localCopy = a.Items.Single(x => x.ServerId == null && x.Local?.Cues[0].Text == "компьютер");
        localCopy.Rename("черновик");
        a.SetRemoved(localCopy, true);
        Check(localCopy.Pending == null && !localCopy.AwaitingTrashSync, "conflict copy stays local");

        // Пока ПК не работал, кабинет очистил корзину. Правка сохраняется
        // локально и больше не порождает запросы к удалённой записи.
        row.SetLocalText(new(new(), [new(0, 100, null, "пока не отправлено")]));
        a.SetRemoved(row, true);
        row.Expires = DateTimeOffset.UtcNow.AddDays(-1);
        remote.expired = true;
        await Read(a);
        a.ExpireAudio();
        Check(a.Items.Contains(row) && row is {Removed:false, Pending:null, CloudDeleted:true}
            && row.Local?.Cues[0].Text == "пока не отправлено", "local edit survives remote expiry");
        row.Rename("после очистки кабинета");
        Check(row.Pending == null && await Send(a) == 0 && remote.creates == 0, "no PATCH after expiry");

        // На другом ПК нет локальных записей предыдущего аккаунта, даже
        // если текст до переключения ни разу не попал в сеть.
        var isolated = Path.Combine(root, "private");
        var home = new Library(isolated);
        home.SwitchAccount(user.AccountId);
        home.Add(new Recording { Title = "не отправлялась", Local = remote.document });
        home = new Library(isolated);
        var other = user with { AccountId = "second" };
        home.SwitchAccount(other.AccountId);
        Check(!home.Items.Single().VisibleFor(other.AccountId), "private recording hidden");
        await home.PushChangesAsync(remote, other, () => true, []);
        Check(remote.creates == 0, "no cross-account creation");
        home.SwitchAccount(user.AccountId);
        Check(home.Items.Single().VisibleFor(user.AccountId), "original account sees recording");

        var guestDir = Path.Combine(root, "guest");
        var guest = new Library(guestDir);
        guest.Add(new Recording { Title = "до входа", Local = remote.document });
        guest.SwitchAccount(user.AccountId);
        guest = new Library(guestDir);
        guest.SwitchAccount(other.AccountId);
        Check(!guest.Items.Single().VisibleFor(other.AccountId), "first sign-in binds guest recording offline");
        await guest.PushChangesAsync(remote, other, () => true, []);
        Check(remote.creates == 0, "guest recording cannot follow next account");

        // На ПК лежит единственный оригинал. Кабинет успел его восстановить
        // до окончания семи дней, но ПК был выключен до истечения срока.
        remote = new AccountSyncCheck();
        await Send(home);
        var sound = home.Items.Single();
        Directory.CreateDirectory(home.Folder(sound));
        sound.AudioName = "local.wav";
        File.WriteAllBytes(Path.Combine(home.Folder(sound), sound.AudioName), [1, 2]);
        var old = (DateTimeOffset.UtcNow.AddDays(-8) - DateTimeOffset.UnixEpoch).TotalSeconds;
        remote.entry = remote.entry with { TrashedAt = old, Version = 1 };
        await Read(home);
        home = new Library(isolated);
        home.SwitchAccount(user.AccountId);
        sound = home.Items.Single();
        home.ExpireAudio();
        Check(home.Audio(sound) != null && sound.Removed, "offline expired trash kept until server reply");
        remote.entry = remote.entry with { TrashedAt = null, Version = 2 };
        await Read(home);
        Check(!sound.Removed && home.Audio(sound) != null, "remote restoration preserves real audio");
        remote.entry = remote.entry with { TrashedAt = old, Version = 3 };
        await Read(home);
        remote.expired = true;
        await Read(home);
        home.ExpireAudio();
        Check(!Directory.Exists(home.Folder(sound)), "purge confirmed expired trash");
        Console.WriteLine("OK private local owner, offline restore and expiry, preference and document conflicts");

        // Удалённая до первого обмена запись сразу появляется в корзине.
        // После обрыва между PUT и GET не создаём активную копию повторно.
        remote = new AccountSyncCheck { interruptRead = true };
        var fresh = Path.Combine(root, "first-create");
        var c = new Library(fresh);
        c.SwitchAccount(user.AccountId);
        c.Preferences.AutoSyncAccounts.Add(user.AccountId);
        var offline = new Recording { Local = remote.document, Title = "офлайн" };
        c.Add(offline);
        c.SetRemoved(offline, true);
        try { await Send(c); throw new InvalidDataException("expected interrupted GET"); }
        catch (System.Net.Http.HttpRequestException) { }
        c = new Library(fresh);
        c.SwitchAccount(user.AccountId);
        await Send(c);
        await Read(c);
        Check(remote.creates == 1 && remote.entry.TrashedAt != null && c.Items.Single() is
            { Removed: true, Cabinet: not null, Pending: null }, "recover after PUT");
        Console.WriteLine("OK account sync: two PCs, offline edit, rename, trash, restore, conflict, dictionary and preferences");
    }
}
