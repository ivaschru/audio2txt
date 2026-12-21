using System.Net;
using System.Text.Json;
using Audio2TXT;

internal static class ParityCheck
{
    private static void Check(bool value, string reason)
    {
        if (!value) throw new InvalidDataException(reason);
    }

    private static Transcript Document(string a, string b) => new(new() { ["1"] = "Аня", ["2"] = "Борис" },
        [new(0, 1000, "1", a), new(1000, 2000, "2", b)]) { DurationMs = 2200 };

    internal static async Task Run(string root)
    {
        var microphone = new DictationChunker(true);
        microphone.Append(new float[16000]);
        microphone.Append(Enumerable.Repeat(.5f, 1600).ToArray());
        var meter = microphone.Signal.Read();
        Check(meter.Elapsed.TotalMilliseconds == 1100 && meter.Levels.Length == 60 &&
            meter.Levels.Count(x => x == .25f) == 2, "50 ms microphone levels and initial silence");
        microphone.Append(new float[48000]);
        Check(microphone.Signal.Read().Levels.All(x => x == 0) && meter.Levels.Last() == .25f, "signal rolls over without altering snapshot");
        var before = Document("Первая фраза", "Вторая");
        var rows = ReadingParagraph.From(before, true).ToArray();
        Check(rows.Where(r => r.MatchesQuery("БОРИС")).Single() == rows[1] &&
            rows.Where(r => r.MatchesQuery("фраза")).Single() == rows[0] &&
            !rows.Any(r => r.MatchesQuery("третья")) && ReadingParagraph.PlayingAt(rows, 1500) == rows[1],
            "search text and speaker without changing playback");
        var split = before.Split(0, 6);
        Check(split.Cues.Count == 3 && split.Cues[1].Start == 500 && split.Join(0).Matches(before), "split/join");
        var merged = split.MergeSpeakers("2", "1").Retimed(1, "00:00,510", "00:00:01.100", 2200);
        Check(merged.Speakers.Count == 1 && merged.Cues[2].Speaker == "1" &&
            merged.Cues[1].Start == 510 && before.Speakers.Count == 2, "speaker merge and retime leave snapshots intact");
        try { before.Retimed(1, "0:01", "0:03", 2200); throw new Exception("accepted invalid end"); }
        catch (InvalidDataException) { }
        var mine = Document("Один", "Вторая");
        var theirs = Document("Первая фраза", "Два");
        var both = Transcript.Merge(before, mine, theirs);
        Check(both.Disputed is { Count: 0 } && both.Result.Matches(Document("Один", "Два")), "independent edits");
        var contested = Transcript.Merge(before, mine, Document("Другое", "Два"));
        Check(contested.Disputed is [0] && contested.Result.Cues[1].Text == "Два", "one contested row");
        Check(Transcript.Merge(before, split, theirs).Disputed == null, "whole comparison after split");
        var local = new Recording { Local = before };
        local.WriteText(mine);
        local.Offer(theirs);
        Check(local.Working == mine && local.History.Original!.Matches(before) &&
            local.History.Preview!.Matches(theirs) && local.Manual, "recognition preserves draft");
        local.Resolve(local.History.Preview!);
        Check(local.Working!.Matches(theirs) && local.History.Previous!.Matches(mine), "preview choice reversible");
        var wire = new RecordChange(Document: mine, Manual: true).Patch(2, 1990);
        Check(wire["edited"] is true && ((Transcript)wire["document"]!).Cues.Last().End == 1990 &&
            mine.Cues.Last().End == 2000 && !new RecordChange(Document: before).Patch(1).ContainsKey("edited"), "wire metadata only");
        var settings = new Settings();
        for (int i = 0; i < 40; i++) settings.Remember(true, new() { ["speech"] = i });
        Check(settings.Rates(true)["speech"].Count == 32 && settings.Rates(true)["speech"][0] == 8 &&
            settings.Rates(false).Count == 0, "timing mode and window");

        var busy = new HashSet<Guid>();
        var queue = new LocalJobs(busy, () => { });
        var a = new Recording { Local = before };
        var b = new Recording();
        var c = new Recording();
        var d = new Recording();
        var log = new List<string>();
        var gate = new TaskCompletionSource();
        var worker = queue.Add(a, async token =>
        {
            log.Add("A");
            await gate.Task;
            token.ThrowIfCancellationRequested();
            a.SetLocalText(mine);
        });
        await queue.Add(b, _ => { log.Add("B"); return Task.CompletedTask; });
        await queue.Add(c, _ => { log.Add("C"); throw new IOException("test"); });
        await queue.Add(d, _ => { log.Add("D"); return Task.CompletedTask; });
        await queue.Add(d, _ => throw new Exception("duplicate"));
        Check(a.IsRecognizing && !a.InQueue && d.InQueue && !d.IsRecognizing && d.State.EndsWith("4") && busy.Count == 4, "queued in order");
        queue.Cancel(b);
        queue.Cancel(a);
        Check(d.State.EndsWith("3") && log.Count == 1 && busy.Contains(a.Id), "wait for native exit");
        gate.SetResult();
        await worker;
        Check(log.SequenceEqual(["A","C","D"]) && a.Local == before && busy.Count == 0 && !b.InQueue && !c.IsRecognizing && c.State == "test", "late completion and error isolation");

        int calls = 0;
        var delays = new List<int>();
        var output = await UploadRetry.Send(() => ++calls < 4 ?
            Task.FromException<int>(new CloudHttpException((HttpStatusCode)429, "busy", "queue_full")) :
            Task.FromResult(87), delay => { delays.Add(delay); return Task.CompletedTask; });
        Check(output == 87 && delays.SequenceEqual([1000,2000,4000]), "bounded upload retries");
        Check(!new CloudHttpException(HttpStatusCode.Conflict, "Очередь").BalanceRejected &&
            !new CloudHttpException((HttpStatusCode)429, "busy").Retryable, "unrelated errors");
        var balance = JsonSerializer.Deserialize<CloudBalance>("""{"available_time":"1234567 мин 5 с","available_kopecks":777}""", Library.Json)!;
        Check(balance.Display == "1\u202F234\u202F567 мин 5 с" && balance.AvailableKopecks == 777, "balance");
        var job = JsonSerializer.Deserialize<CloudJob>("""{"job_id":"test","state":"queued","finish_seconds":3660,"duration_ms":100,"queue_position":5}""", Library.Json)!;
        Check(job.Progress().Contains("место 5 · до готовности около 1 ч 1 мин"), "ETA");
        var library = new Library(root);
        library.SwitchAccount("owner");
        library.Add(local);
        local.JobId = "test";
        local.PendingStart = new(library.Preferences);
        var jobs = new CloudJobs(library, busy, _ => { });
        int starts = 0;
        Task Poll(bool resume = false) => jobs.PollAsync(local, id => Task.FromResult(new CloudJob(id, "priced", null, 150)),
            _ => throw new Exception("no document"), (_, _) =>
            {
                if (++starts == 1) throw new CloudHttpException(HttpStatusCode.Conflict, "Недостаточно средств на балансе.");
                return Task.CompletedTask;
            }, resume);
        await Poll();
        await Poll();
        Check(local.MissingKopecks != null && starts == 1 && local.ReadyToStart && local.PendingStart == null, "no automatic second charge");
        await Poll(true);
        Check(starts == 2 && local.MissingKopecks == null, "explicit retry");

        // Связывание с уже существующей карточкой допускает повтор.
        // В отличие от него, даже прерванный платный старт одноразовый.
        local.JobId = null;
        local.ServerId = "card";
        await jobs.UploadAsync(local, () => Task.FromResult("rerun"));
        int linked = 0, paid = 0;
        Task Rerun() => jobs.PollAsync(local, id => Task.FromResult(new CloudJob(id, "priced", null, 0)),
            _ => throw new Exception("unexpected download"), (_, _) =>
            {
                paid++;
                Check(local.PendingStart == null, "consumed intent");
                throw new IOException("lost reply");
            }, link: (id, jobId, preview) =>
            {
                Check(id == "card" && jobId == "rerun" && preview && local.PendingStart != null, "link snapshot");
                if (++linked == 1) throw new IOException("network unavailable");
                return Task.CompletedTask;
            });
        await Rerun();
        Check(paid == 0 && local.PendingStart != null, "link before start");
        await Rerun();
        await Rerun();
        Check(linked == 2 && paid == 1 && local.ReadyToStart, "no repeat after lost reply");

        using var releases = JsonDocument.Parse("""
            [{"tag_name":"windows-v2.0.0","draft":false,"prerelease":false,
              "assets":[{"name":"Audio2TXT-2.0.0-Windows-x64-Offline-Setup.exe","digest":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}]},
             {"tag_name":"macos-v9.0.0","draft":false,"prerelease":false},
             {"tag_name":"windows-v4.0.0","draft":true,"prerelease":false},
             {"tag_name":"windows-v3.0.0","draft":false,"prerelease":true}]
            """);
        var release = WindowsRelease.Latest(releases.RootElement);
        Check(release?.Installer?.AbsoluteUri ==
            "https://github.com/ivaschru/audio2txt/releases/download/windows-v2.0.0/Audio2TXT-2.0.0-Windows-x64-Offline-Setup.exe",
            "Windows stable self-contained only");
        using var betas = JsonDocument.Parse("""
            [{"tag_name":"windows-v1.6.9-beta.1","draft":false,"prerelease":true},
             {"tag_name":"windows-v1.6.10-beta.2","draft":false,"prerelease":true},
             {"tag_name":"windows-v1.6.10-beta.1","draft":false,"prerelease":true},
             {"tag_name":"windows-v1.6.11-beta.1","draft":true,"prerelease":true},
             {"tag_name":"windows-v1.6.12-beta.1","draft":false,"prerelease":false},
             {"tag_name":"windows-v1.6.14-rc.1","draft":false,"prerelease":true}]
            """);
        var candidate = WindowsRelease.Latest(betas.RootElement, includeBeta: true)!;
        Check(WindowsRelease.Latest(betas.RootElement) == null && candidate.Beta == 2 &&
            candidate.Page.AbsoluteUri.EndsWith("/windows-v1.6.10-beta.2") && candidate.Installer == null &&
            candidate.NewerThan(new Version(1,6,9), 1) && candidate.NewerThan(candidate.Version, 1) &&
            !candidate.NewerThan(candidate.Version, 2) && !candidate.NewerThan(candidate.Version, 0) &&
            release!.NewerThan(release.Version, 1), "manual beta channel and final release precedence");
        Console.WriteLine("OK transcript editing, comparisons, versions, local FIFO cancellation, rates, retry, balance, ETA and releases");
    }
}
