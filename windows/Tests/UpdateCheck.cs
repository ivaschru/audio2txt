using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Xml.Linq;
using Org.BouncyCastle.Crypto.Parameters;
using Org.BouncyCastle.Crypto.Signers;
using Org.BouncyCastle.Security;

namespace Audio2TXT;

internal static class UpdateCheck
{
    // Только в тестовой сборке. Одноразовая пара позволяет проверить
    // настоящую загрузку и запуск NSIS без доступа CI к ключу выпуска.
    private static readonly Ed25519PrivateKeyParameters TestKey = new(new SecureRandom());
    private static byte[] PublicKey => TestKey.GeneratePublicKey().GetEncoded();
    private static byte[] Sign(WindowsRelease release)
    {
        var signer = new Ed25519Signer();
        signer.Init(true, TestKey);
        byte[] body = UpdatePackage.Message(release);
        signer.BlockUpdate(body, 0, body.Length);
        return signer.GenerateSignature();
    }

    private sealed class Assets(byte[] signature, Func<Stream> installer) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            var url = request.RequestUri!.AbsoluteUri;
            if (!url.StartsWith(WindowsRelease.Releases + "/download/windows-v", StringComparison.Ordinal))
                throw new Exception("Untrusted update URL");
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = url.EndsWith(".exe.sig", StringComparison.Ordinal)
                    ? new ByteArrayContent(signature) : new StreamContent(installer())
            });
        }
    }

    private static WindowsRelease Feed(Version version, int beta, string hash)
    {
        string name = $"Audio2TXT-{version}-Windows-x64-Offline-Setup.exe";
        var item = new
        {
            tag_name = $"windows-v{version}" + (beta > 0 ? $"-beta.{beta}" : ""),
            draft = false, prerelease = beta > 0,
            assets = new[] {
                new {name = name + ".sig", digest = "", browser_download_url = "https://example.invalid/evil"},
                new {name, digest = "sha256:" + hash, browser_download_url = "https://example.invalid/evil"}
            }
        };
        return WindowsRelease.Latest(JsonSerializer.SerializeToElement(new[] { item }), true)!;
    }

    internal static async Task Run(string root)
    {
        var old = new Version(1, 7, 4);
        byte[] bytes = [1, 2, 3];
        var release = Feed(new(1, 7, 5), 1, Convert.ToHexStringLower(SHA256.HashData(bytes)));
        var signature = Sign(release);
        Directory.CreateDirectory(root);
        async Task Reject(WindowsRelease item, byte[] sig, byte[] key, byte[] content, int channel = 1)
        {
            using var client = new HttpClient(new Assets(sig, () => new MemoryStream(content)));
            try
            {
                using var package = await UpdatePackage.Download(client, item, old, channel, key, root, default);
                throw new Exception("Accepted untrusted update");
            }
            catch (InvalidDataException) { }
            if (Directory.EnumerateFiles(root).Any()) throw new Exception("Invalid update left on disk");
        }
        await Reject(release with { Signature = null }, signature, PublicKey, bytes);
        await Reject(release, new byte[64], PublicKey, bytes);
        await Reject(release, signature[..63], PublicKey, bytes);
        await Reject(release, signature, new Ed25519PrivateKeyParameters(new SecureRandom()).GeneratePublicKey().GetEncoded(), bytes);
        await Reject(release, signature, PublicKey, [0, 2, 3]);
        await Reject(release with { Beta = 2 }, signature, PublicKey, bytes);
        await Reject(release with { Beta = 0 }, signature, PublicKey, bytes);
        await Reject(release, signature, PublicKey, bytes, 0);
        foreach (var version in new[] { old, new Version(1, 7, 3) })
        {
            var replay = Feed(version, 1, release.Digest!);
            await Reject(replay, Sign(replay), PublicKey, bytes);
        }
        using var cancel = new CancellationTokenSource();
        using var interrupted = new HttpClient(new Assets(signature, () => { cancel.Cancel(); return new MemoryStream(bytes); }));
        try
        {
            using var bad = await UpdatePackage.Download(interrupted, release, old, 1, PublicKey, root, cancel.Token);
            throw new Exception("Cancelled update left staged");
        }
        catch (OperationCanceledException) { }
        using var valid = new HttpClient(new Assets(signature, () => new MemoryStream(bytes)));
        using (var ok = await UpdatePackage.Download(valid, release, old, 1, PublicKey, root, default))
        {
            UpdatePackage.RemoveUnused(root, ok.PathOnDisk);
            if (!File.Exists(ok.PathOnDisk)) throw new Exception("Pending package deleted");
        }
        if (Directory.EnumerateFiles(root).Any()) throw new Exception("Update cleanup failed");
        // Проверяем все сочетания. Даже ручная кнопка не должна оборвать
        // диктовку, запись или другую операцию, сохранившую данные в памяти.
        for (int mask = 0; mask < 64; ++mask)
        {
            bool Flag(int bit) => (mask & bit) != 0;
            bool allowed = UpdatePackage.CanInstall(Flag(1), Flag(2), Flag(4), Flag(8), Flag(16), Flag(32));
            if (allowed != (mask is 1 or 2 or 3 or 5 or 7)) throw new Exception("Unsafe install state " + mask);
        }
        Console.WriteLine("OK Windows update signature, digest, channel, replay, cancellation, cleanup, 64 idle states");
    }

    // Два режима разделяют проверку релиза на Mac и запуск тестовой
    // установки на выделенном Windows runner. Первый никогда не запускает EXE.
    internal static async Task CheckArtifact(string project, string path, bool install)
    {
        var xml = XDocument.Load(project);
        string Field(string name) => xml.Descendants(name).Single().Value;
        var version = Version.Parse(Field("Version"));
        int beta = int.Parse(Field("WindowsBeta"));
        using var source = File.OpenRead(path);
        string digest = Convert.ToHexStringLower(await SHA256.HashDataAsync(source));
        var release = Feed(version, beta, digest);
        if (Path.GetFileName(path) != release.FileName) throw new Exception("Incorrect filename");
        if (!install)
        {
            UpdatePackage.VerifySignature(release, File.ReadAllBytes(path + ".sig"),
                Convert.FromBase64String(Field("WindowsUpdatePublicKey")));
            Console.WriteLine($"Verified Ed25519 {release.Tag} {digest}");
            return;
        }

        var temp = Directory.CreateTempSubdirectory("Audio2TXT-upgrade-");
        using var client = new HttpClient(new Assets(Sign(release), () => File.OpenRead(path)));
        using var package = await UpdatePackage.Download(client, release, new(1, 7, 4), 1, PublicKey, temp.FullName, default);
        package.CheckFileVersion();
        if (UpdatePackage.CanInstall(false, true, false, true, false, false) ||
            !UpdatePackage.CanInstall(false, true, false, false, false, false))
            throw new Exception("Recording must delay installation");
        using var process = package.Launch();
        using var timeout = new CancellationTokenSource(TimeSpan.FromMinutes(3));
        await process.WaitForExitAsync(timeout.Token);
        if (process.ExitCode != 0) throw new Exception("Upgrade failed: " + process.ExitCode);
        Console.WriteLine("Verified NSIS /S /UPDATE " + release.Tag);
    }
}
