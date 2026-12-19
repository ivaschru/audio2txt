namespace Audio2TXT;

internal sealed partial class Settings
{
    // Коэффициенты времени зависят от компьютера и режима. Ни звук, ни
    // словарь, ни длительности отдельных записей в историю не попадают.
    public Dictionary<string, Dictionary<string, List<double>>> LocalRates { get; set; } = [];

    internal Dictionary<string, List<double>> Rates(bool speakers)
    {
        string mode = speakers ? "dialogue" : "speech";
        if (!LocalRates.TryGetValue(mode, out var rates)) LocalRates[mode] = rates = [];
        return rates;
    }

    internal void Remember(bool speakers, Dictionary<string, double> sample)
    {
        var rates = Rates(speakers);
        foreach (var (phase, value) in sample)
        {
            if (phase is not ("speech" or "voices" or "overlap") || !double.IsFinite(value) || value < 0) continue;
            if (!rates.TryGetValue(phase, out var list)) rates[phase] = list = [];
            list.Add(value);
            if (list.Count > 32) list.RemoveRange(0, list.Count - 32);
        }
    }
}

internal sealed partial class Recording
{
    private string? localStatus;
    [System.Text.Json.Serialization.JsonIgnore] public string? Activity => LocalStatus ?? CloudStatus;
    internal string? LocalStatus
    {
        get => localStatus;
        set { localStatus = value; PropertyChanged?.Invoke(this, new(nameof(Activity))); PropertyChanged?.Invoke(this, new(nameof(State))); }
    }
}

// Все переходы принадлежат диспетчеру окна. Занимаем запись при постановке,
// а модель только при старте. Продолжение после отмены удерживает слот до
// выхода из нативного вызова, иначе две модели могут занять всю память ПК.
internal sealed class LocalJobs(HashSet<Guid> busy, Action changed)
{
    internal sealed record Job(Recording Item, Func<CancellationToken, Task> Work);
    private readonly List<Job> waiting = [];
    private Job? current;
    private CancellationTokenSource? active;
    internal bool Waiting(Recording item) => waiting.Any(x => x.Item == item);
    internal bool Contains(Recording item) => current?.Item == item || Waiting(item);

    internal Task Add(Recording item, Func<CancellationToken, Task> work)
    {
        if (!busy.Add(item.Id)) return Task.CompletedTask;
        waiting.Add(new(item, work));
        if (current == null) return WhenIdle = Drain();
        Renumber();
        return Task.CompletedTask;
    }

    private void Renumber()
    {
        for (int i = 0; i < waiting.Count; i++) waiting[i].Item.LocalStatus = $"В очереди · №{i + 2}";
        changed();
    }

    internal void Cancel(Recording item)
    {
        if (current?.Item == item)
        {
            item.LocalStatus = "Останавливаем…";
            active!.Cancel();
        }
        else if (waiting.RemoveAll(x => x.Item == item) > 0)
        {
            busy.Remove(item.Id);
            item.LocalStatus = null;
        }
        Renumber();
    }

    internal void CancelAll()
    {
        foreach (var job in waiting.ToArray()) Cancel(job.Item);
        if (current != null) Cancel(current.Item);
    }

    internal Task WhenIdle { get; private set; } = Task.CompletedTask;
    private async Task Drain()
    {
        while (waiting.Count > 0)
        {
            current = waiting[0];
            waiting.RemoveAt(0);
            using var source = active = new CancellationTokenSource();
            var row = current.Item;
            row.LocalStatus = "Подготовка…";
            Renumber();
            try
            {
                await current.Work(source.Token);
                row.LocalStatus = null;
            }
            catch (OperationCanceledException) when (source.IsCancellationRequested) { row.LocalStatus = null; }
            catch (Exception ex) { row.LocalStatus = ex.Message; }
            finally
            {
                busy.Remove(row.Id);
                current = null;
                active = null;
                changed();
            }
        }
    }
}
