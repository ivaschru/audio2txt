using Audio2TXT;
using System.Net;

// Тестовый кабинет явно различает пустую карточку и расшифровку.
// Покупок, настоящих записей и сетевых запросов в проверке нет.
internal sealed class CardSyncCheck : IRecordCloud, IRecordingCards
{
    private CloudEntry? entry;
    private Transcript? document;
    private int puts, patches;
    private Action? duringPatch;
    private static void Check(bool success, string reason)
    {
        if (!success) throw new InvalidDataException(reason);
    }
    public Task<LibraryPage> EntriesAsync(CloudAccount account, string query)
    {
        Check(query.StartsWith("?sync=1&cards=1"), "cards cursor");
        return Task.FromResult(new LibraryPage(entry == null ? [] : [entry], [], "page", false, true, true));
    }
    public Task<CloudEntry> SetRecordedAtAsync(string id, double recordedAt, CloudAccount account) =>
        throw new Exception("unexpected date");
    public Task<CloudDocument> DocumentAsync(string id, CloudAccount account) =>
        Task.FromResult(new CloudDocument(entry!, document));
    public Task<CloudEntry> SaveAsync(Recording item, CloudAccount account) =>
        throw new Exception("linked card must use PATCH");
    public Task<CloudEntry> SaveCardAsync(Recording item, CloudAccount account)
    {
        puts++;
        return Task.FromResult(entry = new CloudEntry("card", item.Title, 1950, 100, 1, false,
            item.Id, DocumentVersion: 0, HasTranscript: false, RecordingSource: "Windows"));
    }
    private void WebEdit(Transcript value)
    {
        document = value;
        entry = entry! with { HasTranscript = true, Version = entry.Version + 1, DocumentVersion = entry.DocumentVersion + 1 };
    }
    public Task<CloudEntry?> PatchAsync(string id, Dictionary<string, object?> fields, CloudAccount account)
    {
        patches++;
        if (entry!.Version != (int)fields["version"]!) return Task.FromResult<CloudEntry?>(null);
        Check(fields["edited"] is true && !fields.ContainsKey("audio"), "manual marker");
        var text = (Transcript)fields["document"]!;
        if (text.Cues[0].Text == "422") throw new CloudHttpException((HttpStatusCode)422, "граница");
        Check(text.Cues[^1].End == 1950, "server duration");
        WebEdit(text);
        duringPatch?.Invoke();
        duringPatch = null;
        return Task.FromResult<CloudEntry?>(entry);
    }

    public static async Task Run(string root)
    {
        var account = new CloudAccount("", "owner", "", DateTimeOffset.MaxValue);
        var library = new Library(root);
        library.SwitchAccount(account.AccountId);
        var item = new Recording { Title = "Проверка", Duration = 2000, AudioName = "audio.wav" };
        Directory.CreateDirectory(library.Folder(item));
        File.WriteAllBytes(Path.Combine(library.Folder(item), item.AudioName), [0,1,2]);
        library.Add(item);
        var cloud = new CardSyncCheck();
        var busy = new HashSet<Guid>();
        Task<int> Send() => library.PushChangesAsync(cloud, account, () => true, busy);
        await library.PullAsync(cloud, account, () => true, busy);
        await library.PushCardsAsync(cloud, account, () => true, busy);
        Check(cloud.puts == 1 && item.ServerId == "card" && !item.HasTranscript, "metadata only");
        var original = new Transcript(new() { ["A"] = "А", ["B"] = "Б" },
            [new(0, 900, "A", "Раз"), new(1000, 2000, "B", "Два")]);
        item.Offer(original);
        Transcript Change(Transcript input, int index, string text) => input.Replace(index, input.Cues[index] with { Text = text });
        var edited = Change(original, 0, "Один");
        item.WriteText(edited);
        cloud.duringPatch = () => item.WriteText(Change(edited, 1, "Набор"));
        await Send();
        Check(item.Pending?.Document?.Cues[1].Text == "Набор", "typing while posting");
        await Send();
        Check(item.Pending == null && item.Working!.Cues[1].Text == "Набор" && item.History.Original!.Cues[1].End == 2000,
            "original survives first edit");
        item.WriteText(Change(item.Working!, 0, "Моё"));
        cloud.WebEdit(Change(cloud.document!, 1, "Веб"));
        Check(await Send() == 0 && item.Working!.Cues[0].Text == "Моё" && item.Working.Cues[1].Text == "Веб", "409 clean merge");
        item.WriteText(Change(item.Working!, 0, "ПК"));
        cloud.WebEdit(Change(cloud.document!, 0, "Сайт"));
        Check(await Send() == 1 && item.History.Conflict && item.History.Disputed is [0], "409 conflict");
        library = new Library(root);
        library.SwitchAccount(account.AccountId);
        item = library.Items.Single();
        int attempts = cloud.patches;
        await Send();
        Check(cloud.patches == attempts && item.History.Conflict && item.Working!.Cues[0].Text == "ПК", "restart retains both versions");
        item.Resolve(item.Cabinet!);
        Check(item.Working!.Cues[0].Text == "Сайт" && !item.History.Conflict && item.Pending == null, "choose web");
        item.WriteText(Change(item.Working!, 0, "  "));
        await Send();
        Check(cloud.patches == attempts && item.Pending != null, "blank draft not sent");
        item.WriteText(Change(item.Working!, 0, "422"));
        try { await Send(); throw new Exception("missing 422"); }
        catch (InvalidDataException ex) when (ex.Message.Contains("граница")) { }
        Check(item.Pending != null && cloud.patches == attempts + 1 && busy.Count == 0, "422 kept");
        Console.WriteLine("OK recording card, linked PATCH, concurrent typing, 409, restart, draft, 422 and AAC limits");
    }
}
