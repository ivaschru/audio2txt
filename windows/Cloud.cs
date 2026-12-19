using System.Diagnostics;
using System.Net;
using System.Net.Http;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Audio2TXT;

internal sealed class Cloud : IRecordCloud, IRecordingCards, IDictionaryCloud, IPreferenceCloud
{
    private const string Client = "audio2txt-windows";
    private const string Native = "/api/v1/macos";
    private readonly Uri origin;
    private readonly string sessionPath;
    private readonly HttpClient http = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false })
    {
        Timeout = TimeSpan.FromSeconds(80)
    };
    public Uri Cabinet => new(origin, "/audio/library");
    public Uri Editor(string id) => new(origin, $"/audio/editor/{Uri.EscapeDataString(id)}");

    public Cloud(string root, Uri? developmentOrigin = null)
    {
        // Production uses one origin. A local fixture can run against the
        // real protocol without accessing a production account or its token.
        origin = developmentOrigin ?? new Uri("https://audio2txt.ru");
        sessionPath = Path.Combine(root, developmentOrigin is null ? "account.dat" : "test-account.dat");
    }

    public CloudAccount? Restore()
    {
        if (!File.Exists(sessionPath)) return null;
        try
        {
            var bytes = ProtectedData.Unprotect(File.ReadAllBytes(sessionPath), null, DataProtectionScope.CurrentUser);
            var account = JsonSerializer.Deserialize<CloudAccount>(bytes, Library.Json);
            return account is not null && account.Expires > DateTimeOffset.UtcNow ? account : null;
        }
        catch (CryptographicException) { return null; }
        catch (JsonException) { return null; }
    }

    public async Task<CloudAccount> LoginAsync(CancellationToken cancellation, Func<bool> canSwitch)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromMinutes(15));
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        try
        {
            var port = ((IPEndPoint)listener.LocalEndpoint).Port;
            var callback = $"http://127.0.0.1:{port}/oauth/callback";
            var state = RandomToken();
            var verifier = RandomToken();
            var challenge = UrlToken(SHA256.HashData(Encoding.ASCII.GetBytes(verifier)));
            var authorize = new Uri(origin, Native + "/authorize?" + Query(new()
            {
                ["response_type"] = "code", ["client_id"] = Client, ["redirect_uri"] = callback,
                ["code_challenge"] = challenge, ["code_challenge_method"] = "S256", ["state"] = state, ["browser_handoff"] = "1"
            }));
            Open(authorize);
            string code;
            while (true)
            {
                using var connection = await listener.AcceptTcpClientAsync(timeout.Token);
                var stream = connection.GetStream();
                // Each probe gets a short budget. Ignore requests for any
                // other path or state so local browser traffic can't redeem
                // a code belonging to another login attempt.
                using var probe = CancellationTokenSource.CreateLinkedTokenSource(timeout.Token);
                probe.CancelAfter(TimeSpan.FromSeconds(5));
                Dictionary<string, string>? values;
                try { values = await ReadCallbackAsync(stream, callback, state, probe.Token); }
                catch (OperationCanceledException) when (!timeout.IsCancellationRequested) { continue; }
                catch (IOException) { continue; }
                if (values is null) continue;
                if (values.GetValueOrDefault("error") == "access_denied")
                    throw new OperationCanceledException("Вход отменён.");
                code = values.GetValueOrDefault("code") ?? throw new InvalidDataException("Сайт не передал код входа.");
                break;
            }
            var result = await SendAsync<Token>(Native + "/token", HttpMethod.Post, null,
                new { client_id = Client, grant_type = "authorization_code", redirect_uri = callback, code, code_verifier = verifier }, timeout.Token);
            var account = new CloudAccount(result.AccessToken, result.AccountId, result.Email, DateTimeOffset.UtcNow.AddSeconds(result.ExpiresIn));
            timeout.Token.ThrowIfCancellationRequested();
            if (!canSwitch()) throw new InvalidOperationException("Дождитесь окончания обработки и повторите вход.");
            var encoded = JsonSerializer.SerializeToUtf8Bytes(account, Library.Json);
            var temporary = sessionPath + ".tmp";
            File.WriteAllBytes(temporary, ProtectedData.Protect(encoded, null, DataProtectionScope.CurrentUser));
            File.Move(temporary, sessionPath, overwrite: true);
            return account;
        }
        finally { listener.Stop(); }
    }

    private static async Task<Dictionary<string, string>?> ReadCallbackAsync(NetworkStream stream, string callback, string state, CancellationToken token)
    {
        // A loopback callback is a single GET. Bound its request line and
        // never include the OAuth parameters in the response or app logs.
        byte[] line = new byte[8192];
        int length = 0;
        while (length < line.Length)
        {
            if (await stream.ReadAsync(line.AsMemory(length, 1), token) == 0) return null;
            if (line[length++] == (byte)'\n') break;
        }
        var pieces = Encoding.ASCII.GetString(line, 0, length).Trim().Split(' ');
        Dictionary<string, string>? query = null;
        if (pieces.Length == 3 && pieces[0] == "GET" && pieces[1].StartsWith("/oauth/callback?", StringComparison.Ordinal))
        {
            var supplied = new Uri(new Uri(callback), pieces[1]);
            if (supplied.AbsolutePath == "/oauth/callback")
            {
                query = new Dictionary<string, string>(StringComparer.Ordinal);
                foreach (var field in supplied.Query.TrimStart('?').Split('&'))
                {
                    var pair = field.Split('=', 2);
                    if (pair.Length == 2 && !query.TryAdd(Uri.UnescapeDataString(pair[0]), Uri.UnescapeDataString(pair[1])))
                        return null;
                }
                if (query.GetValueOrDefault("state") != state) query = null;
            }
        }
        var body = Encoding.UTF8.GetBytes(query is null ? "Запрос входа не найден." : "Вернитесь в Audio2TXT.");
        var response = Encoding.ASCII.GetBytes($"HTTP/1.1 {(query is null ? "404 Not Found" : "200 OK")}\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: {body.Length}\r\nConnection: close\r\n\r\n");
        await stream.WriteAsync(response, token);
        await stream.WriteAsync(body, token);
        return query;
    }

    // При замене аккаунта локальный файл уже содержит новый сеанс.
    public Task RevokeAsync(CloudAccount account) =>
        SendAsync<Receipt>(Native + "/revoke", HttpMethod.Post, account);

    public async Task LogoutAsync(CloudAccount account)
    {
        await RevokeAsync(account);
        File.Delete(sessionPath);
    }

    public Task<DictionaryRevision> ReadDictionaryAsync(CloudAccount account) =>
        SendAsync<DictionaryRevision>(Native + "/dictionary", HttpMethod.Get, account);

    public Task<(DictionaryRevision Current, bool Conflict)> SaveDictionaryAsync(
        CloudAccount account, DictionaryRevision input) =>
        SaveRevisionAsync<DictionaryRevision>("/dictionary", HttpMethod.Post, account, input);

    public Task<PreferenceRevision> ReadPreferencesAsync(CloudAccount account) =>
        SendAsync<PreferenceRevision>(Native + "/preferences", HttpMethod.Get, account);

    public Task<(PreferenceRevision Current, bool Conflict)> SavePreferencesAsync(
        CloudAccount account, Dictionary<string, object> changes) =>
        SaveRevisionAsync<PreferenceRevision>("/preferences", HttpMethod.Patch, account, changes);

    private async Task<(T Current, bool Conflict)> SaveRevisionAsync<T>(
        string path, HttpMethod method, CloudAccount account, object body)
    {
        using var request = Request(Native + path, method, account);
        request.Content = JsonContent.Create(body, options: Library.Json);
        using var response = await http.SendAsync(request);
        // Для профиля 409 возвращает текущие значения вместе с ревизией.
        bool conflict = response.StatusCode == HttpStatusCode.Conflict;
        if (!conflict) await CheckAsync(response);
        var snapshot = await response.Content.ReadFromJsonAsync<T>(Library.Json)
            ?? throw new InvalidDataException("Сервер не вернул настройки.");
        return (snapshot, conflict);
    }

    public async Task<CloudEntry?> PatchAsync(string id, Dictionary<string, object?> changes, CloudAccount account)
    {
        using var request = Request(Resource(id), HttpMethod.Patch, account);
        request.Content = JsonContent.Create(changes, options: Library.Json);
        using var response = await http.SendAsync(request);
        // При конфликте записи для сравнения потребуется весь документ.
        if (response.StatusCode == HttpStatusCode.Conflict) return null;
        await CheckAsync(response);
        return await response.Content.ReadFromJsonAsync<CloudEntry>(Library.Json)
            ?? throw new InvalidDataException("Сервер не вернул запись.");
    }

    public Task<LibraryPage> EntriesAsync(CloudAccount account, string query) =>
        SendAsync<LibraryPage>(Native + "/library" + query, HttpMethod.Get, account);

    public Task<CloudDocument> DocumentAsync(string id, CloudAccount account) =>
        SendAsync<CloudDocument>(Resource(id) + "?cards=1&includeOriginal=1", HttpMethod.Get, account);

    public Task<CloudEntry> SaveAsync(Recording item, CloudAccount account) =>
        SendAsync<CloudEntry>(Resource(item.Id.ToString()), HttpMethod.Put, account,
            new DocumentPayload(item.Title, item.Duration, item.Working?.Submitted(item.CardDuration),
                item.RecordedAt, item.Pending?.TrashedAt, item.Manual ? true : null));

    public Task<CloudEntry> SaveCardAsync(Recording item, CloudAccount account) =>
        SendAsync<CloudEntry>(Native + "/recordings/" + item.Id, HttpMethod.Put, account,
            new { item.Title, item.Duration, recordedAt = item.RecordedAt, sourceClient = "Windows" });

    public Task<Receipt> LinkAsync(string card, string jobId, bool preview, CloudAccount account) =>
        SendAsync<Receipt>(Resource(card) + "/processing", HttpMethod.Post, account, new { jobId, preview });

    public Uri BuyMinutes => new(origin, "/audio/wallet/buy");
    public Task<CloudBalance> BalanceAsync(CloudAccount account) =>
        SendAsync<CloudBalance>("/api/v1/balance", HttpMethod.Get, account);

    // Исправляем только метаданные. Повторный PUT затёр бы правки в кабинете.
    public Task<CloudEntry> SetRecordedAtAsync(string id, double recordedAt, CloudAccount account) =>
        SendAsync<CloudEntry>(Resource(id) + "/recorded-at", HttpMethod.Patch, account, new { recordedAt });

    public async Task DownloadAsync(string id, string path, CloudAccount account)
    {
        using var request = Request(Resource(id) + "/audio", HttpMethod.Get, account);
        using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead);
        if (!response.IsSuccessStatusCode) await CheckAsync(response);
        await using var target = File.Create(path);
        await response.Content.CopyToAsync(target);
    }

    public Task<CloudJob> JobAsync(string id, CloudAccount account) =>
        SendAsync<CloudJob>("/api/v1/jobs/" + Uri.EscapeDataString(id), HttpMethod.Get, account);

    public Task<Receipt> StartAsync(string id, CloudAccount account, TranscriptionDictionary dictionary) =>
        SendAsync<Receipt>(Native + "/jobs/" + Uri.EscapeDataString(id) + "/start", HttpMethod.Post, account,
            dictionary.StartPayload());

    public async Task<string> UploadAsync(string path, Recording item, bool speakers, CloudAccount account, Action<double> progress)
    {
        await using var audio = File.OpenRead(path);
        var fingerprint = Convert.ToHexStringLower(await SHA256.HashDataAsync(audio));
        var name = string.Concat(item.Title.EnumerateRunes().Take(140).Select(x => x.ToString())) + Path.GetExtension(path);
        var upload = await UploadRetry.Send(() => SendAsync<Upload>("/api/v1/uploads", HttpMethod.Post, account,
            new UploadPayload(name, audio.Length, fingerprint, speakers, item.RecordedAt)));
        var offset = upload.Offset;
        if (offset < 0 || offset > audio.Length || upload.ChunkSize is <= 0 or > 32 * 1024 * 1024)
            throw new InvalidDataException("Сервер вернул недопустимые параметры загрузки.");
        var buffer = new byte[upload.ChunkSize];
        var route = "/api/v1/uploads/" + Uri.EscapeDataString(upload.UploadId);
        while (offset < audio.Length)
        {
            audio.Position = offset;
            var size = (int)Math.Min(buffer.Length, audio.Length - offset);
            await audio.ReadExactlyAsync(buffer.AsMemory(0, size));
            var confirmed = await UploadRetry.Send(async () =>
            {
                using var request = Request(route, HttpMethod.Patch, account);
                request.Content = new ByteArrayContent(buffer, 0, size);
                request.Content.Headers.ContentType = new("application/octet-stream");
                request.Headers.Add("Upload-Offset", offset.ToString(System.Globalization.CultureInfo.InvariantCulture));
                using var response = await http.SendAsync(request);
                if (response.StatusCode != HttpStatusCode.Conflict) await CheckAsync(response);
                return await response.Content.ReadFromJsonAsync<OffsetResult>(Library.Json);
            });
            if (confirmed is null || confirmed.Offset <= offset || confirmed.Offset > audio.Length)
                throw new InvalidDataException("Сервер не подтвердил блок. Повторите отправку.");
            offset = confirmed.Offset;
            progress((double)offset / audio.Length);
        }
        return (await UploadRetry.Send(() => SendAsync<Finished>(route + "/finish", HttpMethod.Post, account))).JobId;
    }

    private static string Resource(string id) => Native + "/library/" + Uri.EscapeDataString(id);
    private static string RandomToken() => UrlToken(RandomNumberGenerator.GetBytes(32));
    private static string UrlToken(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');
    private static string Query(Dictionary<string, string> fields) =>
        string.Join("&", fields.Select(field => Uri.EscapeDataString(field.Key) + "=" + Uri.EscapeDataString(field.Value)));
    public static void Open(Uri uri) => Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });

    private HttpRequestMessage Request(string route, HttpMethod method, CloudAccount? account)
    {
        var request = new HttpRequestMessage(method, new Uri(origin, route));
        if (account is not null) request.Headers.Authorization = new("Bearer", account.AccessToken);
        request.Headers.Accept.ParseAdd("application/json");
        return request;
    }

    private async Task<T> SendAsync<T>(string route, HttpMethod method, CloudAccount? account, object? body = null, CancellationToken token = default)
    {
        using var request = Request(route, method, account);
        if (body is not null) request.Content = JsonContent.Create(body, options: Library.Json);
        using var response = await http.SendAsync(request, token);
        await CheckAsync(response);
        return await response.Content.ReadFromJsonAsync<T>(Library.Json, token) ?? throw new InvalidDataException("Пустой ответ Audio2TXT.");
    }

    private static async Task CheckAsync(HttpResponseMessage response)
    {
        if (response.IsSuccessStatusCode) return;
        ApiError? details = null;
        try { details = await response.Content.ReadFromJsonAsync<ApiError>(Library.Json); }
        catch (JsonException) { }
        throw new CloudHttpException(response.StatusCode, details?.Error ?? $"Ошибка сервера ({(int)response.StatusCode}).", details?.Code);
    }

    private sealed record Token(
        [property: System.Text.Json.Serialization.JsonPropertyName("access_token")] string AccessToken,
        [property: System.Text.Json.Serialization.JsonPropertyName("account_id")] string AccountId,
        string Email,
        [property: System.Text.Json.Serialization.JsonPropertyName("expires_in")] int ExpiresIn);
    internal sealed record Receipt(bool Ok);
    private sealed record ApiError
    {
        [System.Text.Json.Serialization.JsonPropertyName("error")]
        public string? Error { get; init; }
        public string? Code { get; init; }
    }
    private sealed record Upload(string UploadId, long Offset, int ChunkSize)
    {
        [JsonPropertyName("upload_id")]
        public string? IdSnake { init { if (value is not null) UploadId = value; } }
        [JsonPropertyName("chunk_size")]
        public int ChunkSnake { init => ChunkSize = value; }
    }
    private sealed record OffsetResult(long Offset);
    private sealed record Finished(string JobId)
    {
        [JsonPropertyName("job_id")]
        public string? JobSnake { init { if (value is not null) JobId = value; } }
    }
}
