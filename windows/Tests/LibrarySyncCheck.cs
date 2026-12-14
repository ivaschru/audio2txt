using System.Net.Http;
using System.Text.Json;
using Audio2TXT;

// Границы страниц и ошибки задаём здесь, а согласование и файл библиотеки
// берём прямо из Windows-клиента. Сеть и аккаунт пользователя не нужны.
internal sealed class LibrarySyncCheck : ILibraryCloud
{
    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidDataException(message);
    }

    private readonly Queue<LibraryPage> pages = new();
    private readonly List<string> requests = [];
    private readonly List<string> documents = [];
    private readonly Dictionary<string, CloudEntry> available = [];
    private readonly HashSet<Guid> busy = [];

    public Task<LibraryPage> EntriesAsync(CloudAccount account, string query)
    {
        requests.Add(query);
        if (!pages.TryDequeue(out var page)) throw new HttpRequestException("offline");
        foreach (var entry in page.Entries) available[entry.Id] = entry;
        return Task.FromResult(page);
    }

    public Task<CloudDocument> DocumentAsync(string id, CloudAccount account)
    {
        documents.Add(id);
        var entry = available[id];
        var text = new Transcript(new(), [new(0, 1000, null, $"v{entry.Version}")]);
        return Task.FromResult(new CloudDocument(entry, text));
    }

    public Task<CloudEntry> SetRecordedAtAsync(string id, double recordedAt, CloudAccount account) =>
        Task.FromResult(available[id] with { RecordedAt = recordedAt, NeedsRecordedAt = false });

    public static async Task Run(string root)
    {
        var remote = new LibrarySyncCheck();
        var library = new Library(root);
        var one = new CloudAccount("", "one", "", DateTimeOffset.MaxValue);
        var two = one with { AccountId = "two" };
        Task<bool> Read(CloudAccount user) => library.PullAsync(remote, user, () => true, remote.busy);
        var rows = Enumerable.Range(1, 1000)
            .Select(i => new CloudEntry(i.ToString(), $"Запись {i}", 1000, 1700000000 + i, 1, true, null)).ToArray();
        library.SwitchAccount("one");
        foreach (var batch in rows.Chunk(100))
        {
            var end = batch[^1].Id;
            remote.pages.Enqueue(new(batch.ToList(), [], "next-" + end, end != "1000", end == "100"));
        }
        Check(await Read(one) && remote.requests.Count == 10 && remote.requests[0] == "?sync=1" &&
            library.Items.Count == 1000 && remote.documents.Count == 1000, "initial full sync");

        library = new Library(root);
        library.SwitchAccount(one.AccountId);
        remote.documents.Clear();
        remote.pages.Enqueue(new([], [], "next-1000", false, false));
        Check(await Read(one) && remote.requests[^1] == "?sync=1&cursor=next-1000" &&
            remote.documents.Count == 0 && library.Items.All(x => x.ServerId != null), "empty delta after restart");

        // При потере сети на второй странице ничего не удаляем и повторяем
        // запрос со старым курсором. Пустая страница тоже может быть не последней.
        var remove = new LibraryPage([], ["2"], "middle", true, false);
        var cached = library.Items.Single(x => x.ServerId == "2");
        cached.Local = cached.Cabinet;
        remote.pages.Enqueue(remove);
        try { await Read(one); throw new Exception("expected offline"); }
        catch (HttpRequestException) { }
        Check(cached.ServerId == "2" && remote.requests[^1] == "?sync=1&cursor=middle", "interrupted page");
        remote.pages.Enqueue(remove);
        remote.pages.Enqueue(new([rows[0] with { Version = 2 }, rows[2] with { Title = "Новое имя", Audio = false, RecordedAt = 1234 }],
            [], "next-1003", false, false));
        Check(await Read(one) && remote.requests[^2] == "?sync=1&cursor=next-1000" &&
            remote.documents.SequenceEqual(["1"]) && cached.ServerId == null && cached.CloudDeleted &&
            cached.Cabinet != null && cached.Local != null &&
            library.Items.Count(x => x.ServerId != null) == 999, "changes only and local copy");
        var third = library.Items.Single(x => x.ServerId == "3");
        Check(third.Title == "Новое имя" && !third.CloudAudio && third.CabinetRecordedAt == 1234, "metadata without fetching text");

        library.SwitchAccount(two.AccountId);
        remote.pages.Enqueue(new([], [], "other", false, true));
        Check(await Read(two) && remote.requests[^1] == "?sync=1", "account isolation");
        library.SwitchAccount(one.AccountId);
        var reset = new LibraryPage([rows[2]], [], "fresh", false, true);
        remote.busy.Add(third.Id);
        remote.pages.Enqueue(reset);
        Check(!await Read(one), "busy item");
        remote.busy.Clear();
        remote.pages.Enqueue(reset);
        Check(await Read(one) && remote.requests[^1] == "?sync=1&cursor=next-1003" &&
            library.Items.Single(x => x.ServerId != null) == third, "reset reconciles the complete snapshot");
        remote.pages.Enqueue(new([rows[2]]));
        remote.pages.Enqueue(JsonSerializer.Deserialize<LibraryPage>("""{"entries":[]}""", Library.Json)!);
        Check(await Read(one) && remote.requests[^2] == "?sync=1&cursor=fresh" &&
            remote.requests[^1] == "?after=3", "legacy pagination reuses first page");
        remote.pages.Enqueue(reset);
        Check(await Read(one) && remote.requests[^1] == "?sync=1", "upgrade after legacy server");
        Console.WriteLine("OK library 1000 rows, delta, metadata, restart, interrupted pages, removal, reset, busy and legacy");
    }
}
