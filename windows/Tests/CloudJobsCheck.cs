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
        var busy = new HashSet<Guid>();
        var jobs = new CloudJobs(library, busy, _ => { });
        static Task<CloudDocument> Download(string id) => Task.FromResult(new CloudDocument(
            new CloudEntry(id, "Текст " + id, 1000, 1, 1, true, null, DocumentVersion: 0),
            new Transcript(new(), [new(0, 1000, null, "Результат " + id)])));
        var started = new List<string>();
        Task Start(string id, TranscriptionDictionary snapshot)
        {
            started.Add(id);
            return Task.CompletedTask;
        }
        Task PollJson(Recording item, string body) => jobs.PollAsync(item,
            _ => Task.FromResult(JsonSerializer.Deserialize<CloudJob>(body, Library.Json)!), Download, Start);

        var upload = new TaskCompletionSource<string>();
        var uploads = 0;
        Task<string> UploadA() { uploads++; return upload.Task; }
        var slow = jobs.UploadAsync(a, UploadA);
        await jobs.UploadAsync(a, UploadA);
        await jobs.UploadAsync(b, () => Task.FromResult("job-b"));
        a.CloudStatus = "73% · Отправляем аудио";
        await PollJson(b, """{"job_id":"job-b","state":"priced","price_kopecks":5200}""");
        Check(busy.SetEquals([a.Id]) && uploads == 1 && a.State == "73% · Отправляем аудио" &&
            started.SequenceEqual(["job-b"]) && b.JobId == "job-b", "independent upload and start");
        upload.SetResult("job-a");
        await slow;
        await jobs.UploadAsync(a, UploadA);
        Check(uploads == 1 && a.JobId == "job-a", "no re-upload of active job");

        // A ещё ждёт сервер, B уже запущено. Только у A должен сохраниться
        // снимок словаря и разрешение продолжить после перезапуска.
        var restart = new Library(root);
        restart.SwitchAccount("first");
        var saved = restart.Items.Single(i => i.Id == a.Id);
        Check(saved.JobId == "job-a" && saved.PendingStart != null &&
            restart.Items.Single(i => i.Id == b.Id).PendingStart == null, "restore unconsumed start only");
        await PollJson(a, """{"job_id":"job-a","state":"priced","price_kopecks":null}""");
        Check(started.Count == 1 && a.PendingStart != null, "wait for missing price");
        var poll = new TaskCompletionSource<CloudJob>();
        var pending = jobs.PollAsync(a, _ => poll.Task, Download, Start);
        await PollJson(a, """{"jobId":"job-a","state":"priced","priceKopecks":125}""");
        Check(started.Count == 1, "no concurrent poll of one job");
        poll.SetResult(new("job-a", "priced", null, 0));
        await pending;
        Check(started.SequenceEqual(["job-b","job-a"]) && busy.Count == 0, "zero is valid");
        await PollJson(a, """{"jobId":"job-a","state":"priced","priceKopecks":125}""");
        Check(a.ReadyToStart && started.Count == 2, "no repeated charge");
        await jobs.PollAsync(a, id => Task.FromResult(new CloudJob(id, "running", "Обработка 65%", null)), Download, Start);
        await jobs.PollAsync(b, id => Task.FromResult(new CloudJob(id, "done", null, null)), Download, Start);
        Check(a.State == "Обработка 65%" && !a.ReadyToStart && b.JobId == null && b.State == "Готово" &&
            b.Cabinet?.Cues.Single().Text == "Результат job-b", "finish other recording independently");
        await jobs.PollAsync(a, id => Task.FromResult(new CloudJob(id, "failed", "Не удалось", null)), Download, Start);
        Check(a.JobId == null && a.State == "Не удалось" && b.State == "Готово", "failure isolation");
        await jobs.UploadAsync(a, () => Task.FromResult("retry"));
        Task<CloudJob> Priced(string id) => Task.FromResult(new CloudJob(id, "priced", null, 500));
        await jobs.PollAsync(a, Priced, Download, (_, _) => Task.FromException(new IOException("offline")));
        Check(a.PendingStart == null && a.JobId == "retry" && a.State == "offline", "ambiguous start retains job");
        await jobs.PollAsync(a, Priced, Download, Start);
        Check(a.ReadyToStart && started.Count == 2, "status check alone cannot start");
        await jobs.PollAsync(a, Priced, Download, Start, resume: true);
        Check(started.SequenceEqual(["job-b","job-a","retry"]), "explicit retry uses same job");
        library.SwitchAccount("other");
        Check(a.JobId == null && !a.ReadyToStart && a.CloudStatus == null, "account isolation");
        Console.WriteLine("OK independent cloud jobs, direct start, retry, restart and account change");
    }
}
