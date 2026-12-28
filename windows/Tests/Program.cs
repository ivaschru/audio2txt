using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text.Json;
using Audio2TXT;

if (args is ["verify-update" or "upgrade-test", string project, string setup])
{
    await UpdateCheck.CheckArtifact(project, setup, args[0] == "upgrade-test");
    return;
}

static void Require(bool condition, string message)
{
    if (!condition) throw new InvalidDataException(message);
}

// Проверяем тело и дедупликацию без отправки данных из тестовой сборки.
{
    var switches = new Settings();
    var previous = JsonSerializer.Deserialize<Settings>("""{"InsertAsYouGo":true,"HoldToDictate":false}""")!;
    Require(switches.SmartFormatting && previous.SmartFormatting && !previous.HoldToDictate,
        "smart formatting on fresh install and upgrade");
    previous.SmartFormatting = false;
    Require(!JsonSerializer.Deserialize<Settings>(JsonSerializer.Serialize(previous))!.SmartFormatting,
        "explicit opt-out survives restart");
    var before = DateTimeOffset.Parse("2026-12-19T20:59:59Z");
    using var first = UsageStatistics.Request(switches, UsageEvent.Active, before);
    Require(first?.RequestUri?.AbsolutePath == "/api/v1/windows/usage", "usage platform");
    Require(UsageStatistics.Request(switches, UsageEvent.Active, before) == null, "usage duplicate");
    UsageStatistics.SetEnabled(switches, false);
    foreach (var e in Enum.GetValues<UsageEvent>())
        Require(UsageStatistics.Request(switches, e, before.AddSeconds(1)) == null, "usage off");
    UsageStatistics.SetEnabled(switches, true);
    var codes = new [] { "active", "transcript_ok", "transcript_error", "dictation_ok", "dictation_error" };
    foreach (var e in Enum.GetValues<UsageEvent>())
    {
        using var req = UsageStatistics.Request(switches, e, before.AddSeconds(1))!;
        Require(req.Method == HttpMethod.Post && req.Content!.Headers.ContentType!.MediaType == "application/octet-stream", "usage POST");
        Require(await req.Content!.ReadAsStringAsync() == codes[(int)e] && req.Headers.Authorization == null && !req.Headers.Contains("Cookie"), "usage body");
    }
}

if (args is ["serve", string resources, string models, string audio])
{
    // One headless browser gets the same local origin as the WPF client.
    // The test runner keeps stdin open until the worker has sent its result.
    using var origin = new EngineOrigin(resources, models, audio);
    Console.WriteLine(origin.Page.AbsoluteUri);
    Console.WriteLine(JsonSerializer.Serialize(origin.TrackOffsets));
    // Для проверки на синтетической записи используем отдельный файл
    // настроек. Ни CLI, ни тесты не читают словарь владельца компьютера.
    var dictionaryFile = Environment.GetEnvironmentVariable("AUDIO2TXT_TEST_DICTIONARY");
    var dictionary = string.IsNullOrEmpty(dictionaryFile) ? null : new TranscriptionDictionary(
        JsonSerializer.Deserialize<Settings>(File.ReadAllText(dictionaryFile), Library.Json)!);
    using var jobs = new NativeInference(resources, models);
    while (await Console.In.ReadLineAsync() is { Length: > 0 } line)
    {
        using var request = JsonDocument.Parse(line);
        if (dictionary != null && request.RootElement.TryGetProperty("document", out var document))
        {
            var transcript = dictionary.Apply(document.Deserialize<Transcript>(Library.Json)!,
                request.RootElement.GetProperty("speakers").GetBoolean());
            Console.WriteLine(JsonSerializer.Serialize(new { transcript }, Library.Json));
        }
        else Console.WriteLine(jobs.Reply(request.RootElement));
    }
    return;
}

if (args is ["extract", string assets, string sourcePath, string destination])
{
    // Tests/parity.cjs подменяет только транспорт WebView2 и сеть. Обычный
    // клиент получает те же сообщения от комплектного декодера.
    using var origin = new EngineOrigin(assets, assets, sourcePath);
    Console.WriteLine(origin.Page.AbsoluteUri);
    string? temporaryPath = null;
    try
    {
        await CloudAudio.UploadAsync(sourcePath, async wave =>
        {
            while (await Console.In.ReadLineAsync() is { Length: > 0 } line)
            {
                using var request = JsonDocument.Parse(line);
                var msg = request.RootElement;
                if (msg.GetProperty("type").GetString() == "extracted") return;
                var bytes = msg.GetProperty("bytes").GetBytesFromBase64();
                wave.Write(bytes, 0, bytes.Length);
                Console.WriteLine(JsonSerializer.Serialize(new { id = msg.GetProperty("id") }));
            }
            throw new EndOfStreamException();
        }, path =>
        {
            Require(path != sourcePath && Path.GetExtension(path) == ".wav", "video reached upload");
            temporaryPath = path;
            File.Copy(path, destination);
            return Task.FromResult("job");
        });
    }
    catch (EndOfStreamException)
    {
        // При ошибке декодера тест закрывает канал вместо сообщения
        // extracted. Даже непустой, но незавершённый WAV отправлять нельзя.
        Environment.ExitCode = 1;
        return;
    }
    Require(!File.Exists(temporaryPath) && File.Exists(sourcePath), "cloud extraction cleanup");
    Console.WriteLine("""{"type":"saved"}""");
    return;
}

if (args is ["models", string resourcesPath, string modelPath])
{
    // Match against an existing read-only Mac cache without creating markers.
    foreach (var file in ModelStore.Manifest(resourcesPath))
    {
        Require(await ModelStore.MatchesAsync(Path.Combine(modelPath, file.File), file.Digest), file.File);
        Console.WriteLine("OK " + file.File);
    }
    return;
}

var temporary = Directory.CreateTempSubdirectory("Audio2TXT-tests-");
try
{
    SelfTest.Run(null);
    Console.WriteLine("OK dictionary migration, spelling, speaker boundaries and cloud payload");
    Console.WriteLine("OK touch tap, vertical scroll, partial and full left swipe, reversal and right swipe");
    await CardSyncCheck.Run(Path.Combine(temporary.FullName, "cards"));
    await UpdateCheck.Run(Path.Combine(temporary.FullName, "updates"));
    await ParityCheck.Run(Path.Combine(temporary.FullName, "parity"));
    await ModelDownloadCheck.Run(Path.Combine(temporary.FullName, "model-check"));
    await CloudJobsCheck.Run(Path.Combine(temporary.FullName, "jobs"));
    await LibrarySyncCheck.Run(Path.Combine(temporary.FullName, "sync"));
    await AccountSyncCheck.Run(Path.Combine(temporary.FullName, "profile"));
    Console.WriteLine("OK visible library sync, recording date, legacy API, payloads, paragraph and subtitle boundaries");
    Console.WriteLine("OK playback scrub, paused seek, cancellation, keyboard and source reset");
    Console.WriteLine("OK 120 cues TXT, CSV, JSON, SRT, VTT, DOCX");
    var download = EngineProgress.Download(235_000_000, 500_000_000);
    Require(download.Percent == 47 && download.Display == "Загрузка моделей · 47% · 235 из 500 МБ",
        "download percentage and volume use the same bytes");
    Require(EngineProgress.Download(623, 623).Display == "Загрузка моделей · 99% · 623 из 623 Б",
        "wait for validation of final file");
    Require(new EngineProgress("Речь", 12).Display == "Речь  12%", "recognition progress");
    var dir = temporary.FullName;
    var engine = Directory.CreateDirectory(Path.Combine(dir, "portable-engine")).FullName;
    var audioFile = Path.Combine(dir, "private.wav");
    File.WriteAllText(audioFile, "0123456789");
    File.WriteAllText(Path.Combine(engine, "index.html"), "page");
    File.WriteAllText(Path.Combine(engine, "script.js"), "script");
    File.WriteAllText(Path.Combine(dir, "models.json"), "[]");
    using var origin = new EngineOrigin(dir, dir, audioFile);
    using var http = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = origin.Page };
    Require((await http.GetAsync("recording")).StatusCode == HttpStatusCode.NotFound, "cookie");
    Require(await http.GetStringAsync("") == "page", "entry");
    Require(await http.GetStringAsync("/audio/local-assets/script.js") == "script", "worker");
    Require((await http.GetAsync("/audio/local-assets/private.wav")).StatusCode == HttpStatusCode.NotFound, "not an asset");
    var get = new HttpRequestMessage(HttpMethod.Get, "recording");
    get.Headers.Range = new RangeHeaderValue(2, 5);
    using var response = await http.SendAsync(get);
    Require(response.StatusCode == HttpStatusCode.PartialContent &&
        response.Content.Headers.ContentRange?.ToString() == "bytes 2-5/10" &&
        await response.Content.ReadAsStringAsync() == "2345", "range");
    var bad = new HttpRequestMessage(HttpMethod.Get, "recording");
    bad.Headers.Range = new RangeHeaderValue(10, null);
    Require((await http.SendAsync(bad)).StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable, "invalid range");
    Console.WriteLine("OK origin, cookie, assets, recording, ranges");
    // Exact boundaries from macos-v1.2.1. These arrays represent microphone
    // callbacks of 20 ms, including release on the last overlapping frame.
    static DictationChunk? Feed(DictationChunker chunker, int blocks, float value)
    {
        var input = Enumerable.Repeat(value, 320).ToArray();
        DictationChunk? result = null;
        for (int i = 0; i < blocks; i++)
            if (chunker.Append(input) is { } chunk) result = chunk;
        return result;
    }
    var empty = new DictationChunker();
    Require(Feed(empty, 1000, 0) is null && empty.Finish() is null, "empty microphone");
    var paused = new DictationChunker();
    Feed(paused, 100, 0);
    Feed(paused, 50, 0.25f);
    Require(Feed(paused, 30, 0) is null && Feed(paused, 50, 0.25f) is null, "no insertion on pause");
    Require(paused.Finish() is { Samples.Length: 45600, LeadingOverlap: 0, TrailingOverlap: 0 }, "one final phrase");
    var continuous = new DictationChunker();
    Require(Feed(continuous, 1075, 0.1f) is { Samples.Length: 344000, TrailingOverlap: 48000 }, "long speech");
    Require(continuous.Finish() is { Samples.Length: 48000, LeadingOverlap: 48000, TrailingOverlap: 0 }, "flush overlap");
    var natural = new DictationChunker();
    Feed(natural, 940, 0.2f);
    Feed(natural, 10, 0);
    Require(Feed(natural, 50, 0.2f) is { Samples.Length: 302400, TrailingOverlap: 24000 }, "cut in silence");
    Require(natural.Finish() is { Samples.Length: 41600, LeadingOverlap: 24000 }, "resume after pause");
    var delivery = new DictationDelivery();
    delivery.Append("Первая");
    delivery.Acknowledge(6);
    delivery.Append(" и вторая");
    delivery.Append(" фразы.");
    Require(delivery.Pending == " и вторая фразы." && delivery.Full == "Первая и вторая фразы.", "pending words");
    delivery.Acknowledge(delivery.Pending.Length);
    Require(delivery.Pending == "", "no repeated words");
    Console.WriteLine("OK dictation silence, pause, overlapping windows, key release, undelivered suffix");

    // Synthetic channels exercise the actual mixer without using the
    // operator's microphone or sending anything to a playback device.
    TrackPart Tone(string name, double offset, double seconds, int rate, params int[] frequencies)
    {
        var path = Path.Combine(dir, name + ".wav");
        using var file = new AudioMixer.PcmFile(path, rate);
        var sound = new float[(int)(rate * seconds)];
        for (int i = 0; i < sound.Length; i++)
            sound[i] = (float)frequencies.Sum(f => 0.25 * Math.Sin(2 * Math.PI * f * i / rate));
        file.Write(sound, sound.Length);
        return new TrackPart(path, TimeSpan.FromSeconds(offset));
    }
    float[] ReadTrack(string name)
    {
        using var wav = new NAudio.Wave.WaveFileReader(Path.Combine(dir, name + ".wav"));
        Require(wav.WaveFormat.SampleRate == 48000 && wav.Length == 3 * 48000 * 2, name + " duration");
        var result = new float[3 * 48000];
        var data = new byte[result.Length * 2];
        wav.ReadExactly(data);
        for (int i = 0; i < result.Length; i++) result[i] = BitConverter.ToInt16(data, 2 * i) / 32768f;
        return result;
    }
    static double Bin(float[] data, double start, int hz)
    {
        double re = 0, im = 0;
        for (int n = 0; n < 12000; n++)
        {
            var v = data[(int)(48000 * start) + n];
            re += v * Math.Cos(2 * Math.PI * hz * n / 48000);
            im += v * Math.Sin(2 * Math.PI * hz * n / 48000);
        }
        return Math.Sqrt(re * re + im * im) / 6000;
    }
    // Устройство то же, но одну секунду от него нет пакетов. Тестируем
    // запись настоящего WAV и небольшую задержку второго callback.
    using (var resumed = new AudioMixer.PcmFile(Path.Combine(dir, "resumed.wav"), 48000))
    {
        var packet = Enumerable.Repeat(0.25f, 24000).ToArray();
        Require(resumed.WritePacket(packet, packet.Length, TimeSpan.FromSeconds(0.5)) == 24000, "packet start");
        Require(resumed.WritePacket(packet, packet.Length, TimeSpan.FromSeconds(1.02)) == 48000, "packet jitter");
        Require(resumed.WritePacket(packet, packet.Length, TimeSpan.FromSeconds(2.5)) == 120000, "packet gap");
        resumed.WritePacket(packet, packet.Length, TimeSpan.FromSeconds(3));
    }
    var resumedTrack = ReadTrack("resumed");
    Require(resumedTrack[47999] == 0.25f && resumedTrack[48000] == 0 &&
        resumedTrack[95999] == 0 && resumedTrack[96000] == 0.25f, "microphone resumes at 2s");
    var saves = new ProgressLog();
    AudioMixer.Render(dir, TimeSpan.FromSeconds(3), [Tone("voice", 0, 3, 44100, 440)],
        [Tone("two-apps", 0, 1, 48000, 880, 1200), Tone("headphones", 2, 1, 32000, 660)], saves);
    var micTrack = ReadTrack("Microphone");
    var systemTrack = ReadTrack("System");
    var combined = ReadTrack("Audio");
    Require(Bin(micTrack, 0.3, 440) > 0.23 && Bin(micTrack, 0.3, 880) < 0.002, "mic isolated");
    Require(Bin(systemTrack, 0.3, 880) > 0.23 && Bin(systemTrack, 0.3, 1200) > 0.23 &&
        Bin(systemTrack, 0.3, 440) < 0.002, "both apps isolated");
    foreach (var hz in new[] { 440, 880, 1200 })
        Require(Bin(combined, 0.3, hz) is > 0.11 and < 0.14, "mix " + hz);
    Require(Bin(combined, 1.3, 440) > 0.11 && Bin(combined, 1.3, 880) < 0.002 &&
        Bin(combined, 2.3, 660) > 0.11, "gap and new output");
    Require(saves.Values[^1] == 100 && saves.Values.SequenceEqual(saves.Values.Order()), "save progress");
    Console.WriteLine("OK 3s WAV, 44.1/48/32 kHz, two app tones, mic, gap, device change and progress");


    var original = Path.Combine(dir, "Audio.wav");
    using (var meeting = new EngineOrigin(dir, dir, original))
    using (var client = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = meeting.Page })
    {
        Require(meeting.TrackOffsets is [0, 0] && origin.TrackOffsets == null, "recorded pair only");
        Require((await client.GetAsync("system")).StatusCode == HttpStatusCode.NotFound, "private loopback");
        await client.GetStringAsync("");
        foreach (var track in new[] { "microphone", "system" })
        {
            var bytes = await client.GetByteArrayAsync(track);
            Require(bytes.SequenceEqual(File.ReadAllBytes(Path.Combine(dir, track == "system" ?
                "System.wav" : "Microphone.wav"))), "aligned source " + track);
        }
    }
    Require(await CloudAudio.UploadAsync(original, _ => throw new Exception("WAV recoded"),
        path => Task.FromResult(path)) == original && File.Exists(original), "WAV unchanged");
    // У переименованного MP4 проверяем обе ветви отказа: без дорожки
    // загрузка не вызывается, при сетевой ошибке временный WAV удаляется.
    var disguised = Path.Combine(dir, "video.mp3");
    File.WriteAllBytes(disguised, [0, 0, 0, 20, 102, 116, 121, 112, 105, 115, 111, 109]);
    string? sent = null;
    try
    {
        await CloudAudio.UploadAsync(disguised, _ => Task.CompletedTask, path => Task.FromResult(sent = path));
        throw new Exception("empty WAV accepted");
    }
    catch (InvalidDataException) { }
    Require(sent == null && File.Exists(disguised), "empty extraction must not upload video");
    try
    {
        await CloudAudio.UploadAsync(disguised, wave =>
        {
            wave.Write([1, 0, 2, 0], 0, 4);
            return Task.CompletedTask;
        }, path =>
        {
            sent = path;
            using var wav = new NAudio.Wave.WaveFileReader(path);
            Require(wav.WaveFormat.SampleRate == 16000 && wav.Length == 4, "complete mono WAV");
            throw new HttpRequestException();
        });
    }
    catch (HttpRequestException) { }
    Require(sent != null && !File.Exists(sent) && File.Exists(disguised), "upload failure cleanup");
    Console.WriteLine("OK direct WAV, disguised video, empty track and failed upload cleanup");

    // Upgrade the previous single-account format in isolation. Expiry must
    // preserve cached cloud content and must never follow the import source.
    var store = Directory.CreateDirectory(Path.Combine(dir, "testlibrary")).FullName;
    var doc = new Transcript(new(), [new(0, 1000, null, "Речь")]) { DurationMs = 2500 };
    Library.Write(Path.Combine(store, "library.json"), new[] {
        new { title = "Ранее", removed = true, accountId = "one", serverId = "first", cabinet = doc } });
    using (var wire = JsonDocument.Parse(JsonSerializer.Serialize(new { client_id = "audio2txt-windows", document = doc }, Library.Json)))
    {
        Require(wire.RootElement.GetProperty("client_id").GetString() == "audio2txt-windows", "OAuth properties");
        Require(!wire.RootElement.GetProperty("document").GetProperty("cues")[0].TryGetProperty("time", out _), "UI-only time");
    }
    var lib = new Library(store);
    lib.SwitchAccount("one");
    lib.ExpireAudio();
    var old = lib.Items.Single();
    Require(old.Expires > DateTimeOffset.Now.AddDays(6) && old.Cabinet?.DurationMs == 2500, "grace and migration");
    lib.SetRemoved(old, false);
    Require(old.Expires == null && old.Pending == null && !old.VisibleFor("two"), "local legacy restore and scope");
    var local = await lib.ImportAsync(audioFile);
    local.Local = doc;
    local.ServerId = "second";
    local.Cabinet = doc;
    lib.SwitchAccount("two");
    Require(local.ServerId == null && local.Local != null && local.Cabinet == null, "account isolation");
    local.ServerId = "third";
    lib.SwitchAccount("one");
    Require(local.ServerId == "second", "return to first account");
    // То же локальное действие, что у кнопки корзины после свайпа.
    // Проверяем привязку к кабинету до и после восстановления с диска.
    lib.SetRemoved(local, true);
    var reopened = new Library(store);
    reopened.SwitchAccount("one");
    var deleted = reopened.Items.Single(row => row.Id == local.Id);
    Require(deleted.Removed && deleted.ServerId == "second" && !deleted.CloudDeleted &&
        deleted.Cabinet != null && deleted.Local != null && !old.Removed && deleted.Pending?.TrashedAt != null,
        "manual trash survives restart and keeps cloud link");
    lib.SetRemoved(local, false);
    Require(local.ServerId == "second" && !local.Removed && local.Pending is { TrashChanged: true, TrashedAt: null },
        "manual restore before first sync keeps cloud link");
    local.Detach();
    Require(local.CloudDeleted && local.Cabinet != null, "keep downloaded text");
    Require(lib.Preferences.Retention == 365, "default audio retention");
    Require(JsonSerializer.Deserialize<Settings>("""{"retention":0}""", Library.Json)!.Retention == 0,
        "preserve unlimited retention");
    lib.Preferences.Retention = 7;
    local.Transcribed = DateTimeOffset.Now.AddDays(-8);
    lib.ExpireAudio();
    Require(lib.Audio(local) == null && File.Exists(audioFile), "retention");
    var txt = lib.SaveText(local, "Раз");
    Require(lib.SaveText(local, "Два") == txt && File.ReadAllText(txt) == "Два", "overwrite TXT");
    lib.SetRemoved(local, true);
    local.Expires = DateTimeOffset.Now.AddSeconds(-1);
    lib.ExpireAudio();
    lib = new Library(store);
    lib.SwitchAccount("two");
    Require(lib.Items[0].Purged && lib.Items[0].ServerId == "third" && !File.Exists(txt), "tombstone");
    Console.WriteLine("OK migration, retention, account switch, restore, tombstones and TXT path");

}
finally { temporary.Delete(recursive: true); }

internal sealed class ProgressLog : IProgress<int>
{
    public readonly List<int> Values = [];
    public void Report(int value) => Values.Add(value);
}


// PDFsharp-WPF needs the Windows font stack. Keep the portable test explicit
// about this difference and execute the real PDF test in --self-test on Windows.
namespace Audio2TXT
{
    internal static partial class TranscriptExport
    {
        private static void Pdf(string path, string title, IEnumerable<string> lines)
            => throw new PlatformNotSupportedException();
    }
}
