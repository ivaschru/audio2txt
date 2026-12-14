using Audio2TXT;
using System.Text.Json;

internal static class CloudJobsCheck
{
    private static void Check(bool success, string reason)
    {
        if (!success) throw new InvalidDataException(reason);
    }

    // Держим ответ по одной записи до явного завершения. Проверка не
    // зависит от таймеров, сервера, наличия настоящего звука и оплаты.
    public static async Task Run(string root)
    {
        var library = new Library(root);
        library.SwitchAccount("first");
        var a = new Recording { Title = "A" };
        var b = new Recording { Title = "B" };
        library.Add(a);
        library.Add(b);
        var selected = a;
        var busy = new HashSet<Guid>();
        string? visibleQuote = null;
        var jobs = new CloudJobs(library, busy, item =>
        {
            if (item == selected) visibleQuote = item.Quote?.JobId;
        });
        static Task<CloudDocument> Download(string id) => Task.FromResult(new CloudDocument(
            new CloudEntry(id, "Текст " + id, 1000, 1, 1, true, null, DocumentVersion: 0),
            new Transcript(new(), [new(0, 1000, null, "Результат " + id)])));
        Task Price(Recording item, long price) =>
            jobs.PollAsync(item, id => Task.FromResult(new CloudJob(id, "priced", null, price)), Download);
        Task PollJson(Recording item, string body) => jobs.PollAsync(item,
            _ => Task.FromResult(JsonSerializer.Deserialize<CloudJob>(body, Library.Json)!), Download);

        var upload = new TaskCompletionSource<string>();
        var uploads = 0;
        Task<string> UploadA() { uploads++; return upload.Task; }
        var slow = jobs.UploadAsync(a, UploadA);
        await jobs.UploadAsync(a, UploadA);
        selected = b;
        await jobs.UploadAsync(b, () => Task.FromResult("job-b"));
        a.CloudStatus = "Загрузка записи 73%";
        await PollJson(b, """{"job_id":"job-b","state":"priced","price_kopecks":5200,"message":"Стоимость"}""");
        Check(busy.SetEquals([a.Id]) && uploads == 1 && a.State == "Загрузка записи 73%" &&
            selected.QuoteTitle == "Расшифровать за 52 ₽" && selected.JobId == "job-b", "independent upload and price");
        upload.SetResult("job-a");
        await slow;
        await jobs.UploadAsync(a, UploadA);
        Check(uploads == 1 && a.JobId == "job-a" && visibleQuote == "job-b", "no re-upload of active job");

        var poll = new TaskCompletionSource<CloudJob>();
        var pending = jobs.PollAsync(a, _ => poll.Task, Download);
        await Price(a, 1234);
        Check(a.Quote == null, "no concurrent poll of one job");
        var started = new List<string>();
        var confirmation = new TaskCompletionSource();
        Task Start(string id) { started.Add(id); return confirmation.Task; }
        var sending = jobs.ConfirmAsync(b, Start);
        await jobs.ConfirmAsync(b, Start);
        Check(busy.SetEquals([a.Id, b.Id]) && started.SequenceEqual(["job-b"]), "confirm while another poll waits");
        selected = a;
        confirmation.SetResult();
        await sending;
        await jobs.ConfirmAsync(b, Start);
        poll.SetResult(new("job-a", "priced", null, 1300));
        await pending;
        Check(visibleQuote == "job-a" && selected.QuoteTitle == "Расшифровать за 13 ₽" && b.Quote == null &&
            started.Count == 1 && busy.Count == 0, "late price belongs to first recording only");

        // После перезапуска цена загружается заново. Идентификаторы обоих
        // заданий сохранены, даже если первым закончил загружаться второй файл.
        var restart = new Library(root);
        restart.SwitchAccount("first");
        Check(restart.Items.Single(i => i.Id == a.Id).JobId == "job-a" &&
            restart.Items.Single(i => i.Id == b.Id).JobId == "job-b" &&
            restart.Items.All(i => i.Quote == null && i.State == "Обработка в облаке"), "resume without stale quote");
        // Настоящий формат GET /api/v1/jobs/{id} — snake_case. Даже
        // если ранее уже была цена, новый ответ без числа её отменяет.
        await PollJson(a, """{"job_id":"job-a","state":"priced","price_kopecks":null,"message":"Стоимость"}""");
        await jobs.ConfirmAsync(a, Start);
        Check(a.JobId == "job-a" && !busy.Contains(a.Id) && a.QuoteTitle == null && visibleQuote == null &&
            a.State.Contains("Стоимость пока недоступна") && started.Count == 1,
            "missing price clears old quote, prevents start and retains pending job");
        await PollJson(a, """{"job_id":"job-a","state":"priced","price_kopecks":2500,"message":"Стоимость"}""");
        Check(visibleQuote == "job-a" && a.QuoteTitle == "Расшифровать за 25 ₽",
            "next poll receives server quote with job_id and price_kopecks");
        await PollJson(a, """{"jobId":"job-a","state":"priced","priceKopecks":0,"message":"Готово"}""");
        Check(visibleQuote == "job-a" && a.QuoteTitle == "Расшифровать за 0 ₽",
            "next poll receives valid zero price without re-upload");
        await jobs.PollAsync(a, id => Task.FromResult(new CloudJob(id, "running", "Обработка 65%", null)), Download);
        await jobs.PollAsync(b, id => Task.FromResult(new CloudJob(id, "done", null, null)), Download);
        Check(a.State == "Обработка 65%" && a.Quote == null && b.JobId == null && b.State == "Готово" &&
            b.Cabinet?.Cues.Single().Text == "Результат job-b", "finish other recording independently");
        await jobs.PollAsync(a, id => Task.FromResult(new CloudJob(id, "failed", "Не удалось", null)), Download);
        Check(a.JobId == null && a.State == "Не удалось" && b.State == "Готово", "failure isolation");
        await jobs.UploadAsync(a, () => Task.FromResult("retry"));
        await Price(a, 500);
        await jobs.ConfirmAsync(a, _ => Task.FromException(new IOException("offline")));
        Check(a.Quote == null && a.JobId == "retry" && a.State == "offline", "ambiguous start retains job");
        await Price(a, 700);
        library.SwitchAccount("other");
        Check(a.JobId == null && a.Quote == null && a.CloudStatus == null, "quote isolation across accounts");
        Console.WriteLine("OK independent cloud jobs, upload progress, prices, one confirmation, retry, restart and account change");
    }
}
