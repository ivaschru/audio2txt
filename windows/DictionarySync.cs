using System.Text.Json.Serialization;

namespace Audio2TXT;

internal sealed record DictionaryRevision(long Revision, string Hints, string Spelling, bool BuiltinsEnabled = true)
{
    // Применяем независимые правки двух полей. Когда обе стороны меняли
    // одно поле, у общих строк учитываем удаление с любой стороны, у новых
    // сохраняем порядок кабинета, а затем добавляем новые строки с ПК.
    private static string MergeLines(string baseline, string local, string remote)
    {
        if (local == baseline || local == remote) return remote;
        if (remote == baseline) return local;
        static IEnumerable<string> Lines(string text) => text.Split('\n',
            StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        var before = Lines(baseline).ToHashSet();
        var current = Lines(local).ToHashSet();
        return string.Join("\n", Lines(remote).Where(x => !before.Contains(x) || current.Contains(x))
            .Union(Lines(local).Where(x => !before.Contains(x))));
    }

    private string Editable => TranscriptionDictionary.EditableSpelling(Spelling, BuiltinsEnabled);

    // Приводим и общую базу, и оба черновика к виду из редактора.
    // Начальная строка в базе при первом обмене позволяет отличить
    // удаление этой строки на другом устройстве от нового правила на ПК.
    internal DictionaryRevision Merge(DictionaryRevision? baseline, DictionaryRevision local) =>
        new(Revision, MergeLines(baseline?.Hints ?? "", local.Hints, Hints),
            MergeLines(baseline?.Editable ?? TranscriptionDictionary.EditableSpelling("", true),
                local.Editable, Editable), false);
}

internal sealed class DictionaryProfile
{
    public string Hints { get; set; } = "";
    public string Spelling { get; set; } = "";
    public bool BuiltinsEnabled { get; set; } = true;
    public DictionaryRevision? Baseline { get; set; }

    // Читаем старый флаг только после загрузки всех полей JSON.
    // Дальнейшие правки, в том числе очистка поля, уже самодостаточны.
    internal DictionaryProfile ForEditing()
    {
        if (BuiltinsEnabled)
        {
            Spelling = TranscriptionDictionary.EditableSpelling(Spelling, true);
            BuiltinsEnabled = false;
        }
        return this;
    }

    internal DictionaryRevision Snapshot(long revision) =>
        new(revision, Hints.ReplaceLineEndings("\n"), Spelling.ReplaceLineEndings("\n"), BuiltinsEnabled);
}

internal sealed partial class Settings
{
    // Старые ключи settings.json читаются как словарь до первого входа.
    // После привязки он принадлежит только этому аккаунту. Гостевой режим
    // и следующие аккаунты больше не наследуют его подсказки или замены.
    private DictionaryProfile guest = new();
    private DictionaryProfile? signedIn;
    public string DictationHints { get => guest.Hints; set => guest.Hints = value; }
    public string DictationSpelling { get => guest.Spelling; set => guest.Spelling = value; }
    public bool DictationBuiltinsEnabled { get => guest.BuiltinsEnabled; set => guest.BuiltinsEnabled = value; }
    public Dictionary<string, DictionaryProfile> Dictionaries { get; set; } = [];
    [JsonIgnore] public DictionaryProfile ActiveDictionary => (signedIn ?? guest).ForEditing();

    internal bool SwitchDictionary(string? owner)
    {
        if (owner == null) { signedIn = null; return false; }
        if (Dictionaries.TryGetValue(owner, out signedIn)) return false;
        signedIn = Dictionaries.Count == 0 ? guest : new DictionaryProfile();
        Dictionaries.Add(owner, signedIn);
        if (signedIn != guest) return false;
        guest = new DictionaryProfile();
        return true;
    }
}

internal interface IDictionaryCloud
{
    Task<DictionaryRevision> ReadDictionaryAsync(CloudAccount account);
    Task<(DictionaryRevision Current, bool Conflict)> SaveDictionaryAsync(CloudAccount account, DictionaryRevision input);
}

internal sealed partial class Library
{
    public async Task SyncDictionaryAsync(IDictionaryCloud cloud, CloudAccount current, Func<bool> visible)
    {
        bool Running() => current.AccountId == account && visible();
        if (!Running()) return;
        var profile = Preferences.ActiveDictionary;
        var remote = await cloud.ReadDictionaryAsync(current);
        if (!Running()) return;
        var local = profile.Snapshot(remote.Revision);
        var merged = remote.Merge(profile.Baseline, local);
        if (merged != remote)
        {
            var reply = await cloud.SaveDictionaryAsync(current, merged);
            if (reply.Conflict)
            {
                // На 409 сервер уже прислал новую ревизию. Повторно считаем
                // разницу от той же базы. При новом конфликте оставляем
                // настройки до следующего планового цикла синхронизации.
                if (!Running() || profile.Snapshot(local.Revision) != local) return;
                merged = reply.Current.Merge(profile.Baseline, local);
                if (merged != reply.Current)
                {
                    reply = await cloud.SaveDictionaryAsync(current, merged);
                    if (reply.Conflict) throw new InvalidOperationException("Словарь изменился. Повторите синхронизацию.");
                }
            }
            merged = reply.Current;
        }

        // Ответ может прийти уже в открытый редактор настроек. Сохраняем
        // исходный снимок отправителя как основу для следующего слияния,
        // чтобы не затереть свежий ввод и не воскресить удалённые строки.
        if (!Running() || profile.Snapshot(local.Revision) != local)
        {
            if (merged != remote)
            {
                profile.Baseline = local;
                SaveSettings();
            }
            return;
        }
        if (profile.Baseline == merged && local == merged) return;
        profile.Hints = merged.Hints;
        profile.Spelling = merged.Spelling;
        profile.BuiltinsEnabled = merged.BuiltinsEnabled;
        profile.Baseline = merged;
        SaveSettings();
    }
}
