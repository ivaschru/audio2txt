using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Audio2TXT;

internal static class ModelDownloadCheck
{
    public static async Task Run(string root)
    {
        Directory.CreateDirectory(root);
        using var server = new TcpListener(IPAddress.Loopback, 0);
        server.Start();
        var url = $"http://{server.LocalEndpoint}";
        var data = "model"u8.ToArray();
        var digest = Convert.ToHexStringLower(SHA256.HashData(data));
        var cached = Path.Combine(root, "cached");
        await File.WriteAllBytesAsync(cached, data);
        var files = new ModelFile[] {
            new("cached", "cached", digest, url + "/cached", url + "/mirror", data.Length),
            new("missing", "missing", digest, url + "/missing", url + "/mirror", data.Length)
        };
        File.WriteAllText(Path.Combine(root, "models.json"), JsonSerializer.Serialize(files, Library.Json));
        var store = new ModelStore(root, root);
        // Ограничиваем время теста и оставляем настоящий HTTP-ответ незавершённым.
        // Даже если ошибочно последует запрос к зеркалу, тест не будет ждать сеть.
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        async Task<TcpClient> ReceiveRequest()
        {
            var client = await server.AcceptTcpClientAsync(timeout.Token);
            using var input = new StreamReader(client.GetStream(), Encoding.ASCII, leaveOpen: true);
            var line = await input.ReadLineAsync(timeout.Token);
            if (line != "GET /missing HTTP/1.1")
                throw new InvalidDataException("Повторная загрузка готового файла или неожиданный запрос к зеркалу.");
            while (!string.IsNullOrEmpty(await input.ReadLineAsync(timeout.Token))) { }
            await client.GetStream().WriteAsync("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nm"u8.ToArray(), timeout.Token);
            return client;
        }

        using var stop = new CancellationTokenSource();
        var download = store.EnsureAsync(null, cancellation: stop.Token);
        using (var first = await ReceiveRequest())
        {
            while (!Directory.EnumerateFiles(root, "*.part").Any()) await Task.Delay(10, timeout.Token);
            stop.Cancel();
            try
            {
                await download.WaitAsync(timeout.Token);
                throw new InvalidDataException("Загрузка не остановилась.");
            }
            catch (OperationCanceledException) when (download.IsCanceled && !timeout.IsCancellationRequested) { }
        }
        if (store.IsReady || server.Pending() || Directory.EnumerateFiles(root, "*.part").Any()
            || File.Exists(Path.Combine(root, "missing")) || !await ModelStore.MatchesAsync(cached, digest))
            throw new InvalidDataException("После отмены нарушено состояние кеша моделей.");

        var retry = store.EnsureAsync(null, cancellation: timeout.Token);
        using var next = await ReceiveRequest();
        await next.GetStream().WriteAsync(data.AsMemory(1), timeout.Token);
        await retry;
        if (!store.IsReady) throw new InvalidDataException("Повторная загрузка не завершилась.");
        // Обновление с готовым распознаванием. У редактора отдельный
        // файл и он не должен участвовать в повторной загрузке записей.
        var editor = new ModelFile("editor-v11.onnx", "", digest, url + "/missing", "", data.Length);
        File.WriteAllText(Path.Combine(root, "editor-model.json"), JsonSerializer.Serialize(editor, Library.Json));
        if (store.EditorReady) throw new InvalidDataException("Редактор не установлен.");
        // Даже при первой установке маркер должен появиться перед
        // последним запросом, если все обязательные файлы проверены.
        File.Delete(Path.Combine(root, "ready-portable-overlap-v2.windows"));
        var additional = store.EnsureAsync(null, cancellation: timeout.Token, includeEditor: true);
        using var request = await ReceiveRequest();
        if (!store.IsReady) throw new InvalidDataException("Загрузка редактора отключила распознавание.");
        await request.GetStream().WriteAsync(data.AsMemory(1), timeout.Token);
        await additional;
        await store.EnsureAsync(null, cancellation: timeout.Token, includeEditor: true);
        if (!store.EditorReady || server.Pending()) throw new InvalidDataException("Повторная загрузка редактора.");
        Console.WriteLine("OK model download cancellation, cache, editor and retry");
    }
}
