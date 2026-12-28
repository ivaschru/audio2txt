using System.Buffers;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Text;

namespace Audio2TXT;

/// <summary>
/// A short-lived, same-origin home for one transcription. The browser's
/// decoder requires a secure context for OPFS and worker modules. Loopback
/// provides that context without an installed server, URL ACL or certificate.
/// Nothing in a request is ever interpreted as a filesystem path.
/// </summary>
internal sealed class EngineOrigin : IDisposable
{
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly CancellationTokenSource stop = new();
    private readonly Dictionary<string, string> files = new(StringComparer.Ordinal);
    private readonly string cookie, entry;
    public Uri Page { get; }
    public int[]? TrackOffsets { get; }

    public EngineOrigin(string resources, string models, string audio)
    {
        // Only modules contained in this release and
        // the one selected audio stream are readable, never the surrounding
        // recording folder, index, account data or arbitrary user files.
        const string prefix = "/audio/local-assets/";
        string engine = Path.Combine(resources, "portable-engine");
        foreach (var file in Directory.EnumerateFiles(engine, "*", SearchOption.AllDirectories))
        {
            if (Path.GetExtension(file) is ".js" or ".mjs" or ".wasm")
                files[prefix + Path.GetRelativePath(engine, file).Replace('\\', '/')] = file;
        }
        // The native graph owns all weights. The unmodified speaker worker
        // still reads two small JSON files for FFT and window parameters.
        foreach (var model in ModelStore.Manifest(resources))
            if (Path.GetFileName(model.File) is "processor_config.json" or "config.json")
                files[prefix + model.Asset] = Path.Combine(models, model.File);

        var job = Guid.NewGuid().ToString("N");
        cookie = $"engine-{job}=1";
        entry = $"/{job}/";
        files[entry] = Path.Combine(engine, "index.html");
        files[entry + "recording"] = audio;
        // AudioMixer уже проставил паузы при смене устройства и выровнял
        // обе дорожки по одному секундомеру. Повторно смещать их нельзя.
        // Импортированные файлы хранятся в собственных каталогах без пары.
        if (Path.GetFileName(audio) == "Audio.wav")
        {
            var folder = Path.GetDirectoryName(audio)!;
            var microphone = Path.Combine(folder, "Microphone.wav");
            var system = Path.Combine(folder, "System.wav");
            if (File.Exists(microphone) && File.Exists(system))
            {
                files[entry + "microphone"] = microphone;
                files[entry + "system"] = system;
                TrackOffsets = [0, 0];
            }
        }
        listener.Start();
        Page = new Uri($"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}{entry}");
        _ = AcceptAsync(stop.Token);
    }

    private async Task AcceptAsync(CancellationToken token)
    {
        try
        {
            while (true)
            {
                var socket = await listener.AcceptTcpClientAsync(token).ConfigureAwait(false);
                // ASR and diarization request different models at the same
                // time. A slow read must not serialize the two workers.
                _ = RespondAsync(socket, token);
            }
        }
        catch (Exception ex) when (token.IsCancellationRequested &&
            ex is OperationCanceledException or SocketException or ObjectDisposedException) { }
    }

    private async Task RespondAsync(TcpClient socket, CancellationToken token)
    {
        using (socket)
        try
        {
            using var stream = socket.GetStream();
            Task Headers(string text) => stream.WriteAsync(
                Encoding.ASCII.GetBytes("HTTP/1.1 " + text + "\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"), token).AsTask();
            // The page sends GETs only, without a body. Do not retain an
            // unbounded request sent to the loopback port by another client.
            var header = new byte[16384];
            int length = 0;
            while (length < header.Length)
            {
                int count = await stream.ReadAsync(header.AsMemory(length), token);
                if (count == 0) return;
                length += count;
                if (header.AsSpan(0, length).IndexOf("\r\n\r\n"u8) >= 0) break;
            }
            if (!header.AsSpan(0, length).EndsWith("\r\n\r\n"u8)) return;
            var lines = Encoding.ASCII.GetString(header, 0, length).Split("\r\n");
            var request = lines[0].Split(' ');
            string? Field(string key) => lines.Skip(1).FirstOrDefault(
                l => l.StartsWith(key + ":", StringComparison.OrdinalIgnoreCase))?[(key.Length + 1)..].Trim();
            var path = request.Length == 3 ? request[1].Split('?')[0] : "";
            // The private page issues an HttpOnly cookie. A different page
            // guessing a model URL or rebinding a DNS name cannot fetch it.
            bool permitted = path == entry || Field("Cookie")?.Split(';').Any(v => v.Trim() == cookie) == true;
            if (request[0] != "GET" || Field("Host") != Page.Authority || !permitted ||
                !files.TryGetValue(path, out string? file) || !File.Exists(file))
            {
                await Headers("404 Not Found\r\nContent-Length: 0");
                return;
            }
            await using var source = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read,
                65536, FileOptions.Asynchronous | FileOptions.SequentialScan);
            long start = 0, end = source.Length - 1;
            var status = "200 OK";
            string extra = path == entry ? $"\r\nSet-Cookie: {cookie}; Path=/; HttpOnly; SameSite=Strict" : "";
            // The shared browser engine validates every Content-Range before
            // loading an 8 MiB block into its model buffer. Both ends are inclusive.
            if (Field("Range") is { } range)
            {
                if (!RangeHeaderValue.TryParse(range, out var value) || value.Unit != "bytes" ||
                    value.Ranges.Count != 1 || value.Ranges.First().From is not long from || from >= source.Length)
                {
                    await Headers($"416 Range Not Satisfiable\r\nContent-Range: bytes */{source.Length}\r\nContent-Length: 0");
                    return;
                }
                start = from;
                end = Math.Min(end, value.Ranges.First().To ?? end);
                source.Position = start;
                status = "206 Partial Content";
                extra += $"\r\nContent-Range: bytes {start}-{end}/{source.Length}";
            }
            var mime = Path.GetExtension(path) switch
            {
                ".js" or ".mjs" => "text/javascript; charset=utf-8",
                ".wasm" => "application/wasm",
                _ when path == entry => "text/html; charset=utf-8",
                _ => "application/octet-stream"
            };
            long remaining = end - start + 1;
            await Headers($"{status}\r\nContent-Type: {mime}\r\nContent-Length: {remaining}\r\nAccept-Ranges: bytes{extra}");
            byte[] buffer = ArrayPool<byte>.Shared.Rent(128 * 1024);
            try
            {
                while (remaining > 0)
                {
                    var n = await source.ReadAsync(buffer.AsMemory(0, (int)Math.Min(buffer.Length, remaining)), token);
                    if (n == 0) break;
                    await stream.WriteAsync(buffer.AsMemory(0, n), token);
                    remaining -= n;
                }
            }
            finally { ArrayPool<byte>.Shared.Return(buffer); }
        }
        // Workers abort sibling downloads on completion or error. The caller
        // of fetch() handles truncated files and reports the processing error.
        catch (Exception ex) when (ex is IOException or SocketException or OperationCanceledException
            or ObjectDisposedException or UnauthorizedAccessException) { }
    }

    public void Dispose()
    {
        stop.Cancel();
        listener.Stop();
        stop.Dispose();
    }
}
