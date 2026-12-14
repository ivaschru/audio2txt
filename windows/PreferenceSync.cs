namespace Audio2TXT;

// Технические параметры устройства (горячие клавиши, срок хранения звука,
// автозапуск, флаг синхронизации) никогда не передаются в кабинет.
internal sealed record PreferenceRevision(long Revision, string Theme, string TextSize,
    bool Diarize, bool ExportSpeakers, bool ExportTimes)
{
    internal static PreferenceRevision From(Settings s, long revision = 0) =>
        new(revision, s.Theme switch { "Тёмная" => "dark", "Светлая" => "light", _ => "system" },
            s.TextSize <= 13 ? "small" : s.TextSize >= 17 ? "large" : "standard",
            s.Speakers, s.ExportNames, s.ExportTimes);

    internal void Apply(Settings s)
    {
        s.Theme = Theme switch { "dark" => "Тёмная", "light" => "Светлая", _ => "Системная" };
        s.TextSize = TextSize switch { "small" => 13, "large" => 18, _ => 15 };
        s.Speakers = Diarize;
        s.ExportNames = ExportSpeakers;
        s.ExportTimes = ExportTimes;
    }

    // Не отправляем старую копию всего профиля после редактирования одного
    // флага. Сервер применит только изменённые ключи к указанной ревизии.
    internal Dictionary<string, object> Changes(PreferenceRevision? baseline, PreferenceRevision remote,
        out bool conflict)
    {
        var patch = new Dictionary<string, object> { ["revision"] = remote.Revision };
        bool collision = false;
        // Первичный профиль берём из настроенного кабинета. Если кабинет
        // пуст, заполняем его с ПК, сохраняя прежнюю тему сайта.
        baseline ??= remote.Revision == 0 ? remote with { Theme = remote.Theme == "system" ? "system" : Theme } : this;
        void Include(string name, object original, object local, object server)
        {
            if (Equals(local, original) || Equals(local, server)) return;
            // При одновременной правке одного ключа оставляем уже принятое
            // значение сервера. Независимые настройки всё равно отправляем.
            if (!Equals(server, original)) collision = true;
            else patch[name] = local;
        }
        Include("theme", baseline.Theme, Theme, remote.Theme);
        Include("textSize", baseline.TextSize, TextSize, remote.TextSize);
        Include("diarize", baseline.Diarize, Diarize, remote.Diarize);
        Include("exportSpeakers", baseline.ExportSpeakers, ExportSpeakers, remote.ExportSpeakers);
        Include("exportTimes", baseline.ExportTimes, ExportTimes, remote.ExportTimes);
        conflict = collision;
        return patch;
    }
}

internal interface IPreferenceCloud
{
    Task<PreferenceRevision> ReadPreferencesAsync(CloudAccount account);
    Task<(PreferenceRevision Current, bool Conflict)> SavePreferencesAsync(CloudAccount account,
        Dictionary<string, object> changes);
}

internal sealed partial class Settings
{
    public Dictionary<string, PreferenceRevision> SyncBases { get; set; } = [];
    public Dictionary<string, PreferenceRevision> AccountPreferences { get; set; } = [];
    public PreferenceRevision? DevicePreferences { get; set; }
    private string? preferenceOwner;

    internal void RememberPreferences()
    {
        if (preferenceOwner != null) AccountPreferences[preferenceOwner] = PreferenceRevision.From(this);
        else DevicePreferences = PreferenceRevision.From(this);
    }

    internal void SwitchPreferences(string? owner)
    {
        // При старте в settings.json видимые поля могут принадлежать
        // предыдущему владельцу. Для гостя оставляем исходный профиль ПК.
        DevicePreferences ??= PreferenceRevision.From(this);
        preferenceOwner = owner;
        (owner != null ? AccountPreferences.GetValueOrDefault(owner) ?? DevicePreferences : DevicePreferences).Apply(this);
    }
}

internal sealed partial class Library
{
    public async Task<bool> SyncPreferencesAsync(IPreferenceCloud cloud, CloudAccount current, Func<bool> active)
    {
        bool Running() => current.AccountId == account && active();
        if (!Running()) return false;
        var owner = current.AccountId;
        var baseline = Preferences.SyncBases.GetValueOrDefault(owner);
        var remote = await cloud.ReadPreferencesAsync(current);
        if (!Running()) return false;
        var local = PreferenceRevision.From(Preferences);
        var changes = local.Changes(baseline, remote, out bool conflict);
        if (changes.Count > 1)
        {
            var reply = await cloud.SavePreferencesAsync(current, changes);
            if (!Running()) return false;
            if (reply.Conflict)
            {
                // Пересчитываем изменения по свежему снимку. Повторять тот же
                // PATCH с новой ревизией опасно при одновременной правке темы.
                changes = local.Changes(baseline ?? remote, reply.Current, out var retryConflict);
                conflict |= retryConflict;
                if (changes.Count > 1)
                {
                    reply = await cloud.SavePreferencesAsync(current, changes);
                    if (reply.Conflict) throw new InvalidOperationException("Настройки изменились. Повторите синхронизацию.");
                }
            }
            remote = reply.Current;
        }
        // Пользователь мог открыть настройки и изменить их за время запроса.
        if (!Running() || PreferenceRevision.From(Preferences) != local) return conflict;
        if (remote == baseline && remote == local with { Revision = remote.Revision }) return conflict;
        remote.Apply(Preferences);
        Preferences.SyncBases[owner] = remote;
        SaveSettings();
        return conflict;
    }
}
