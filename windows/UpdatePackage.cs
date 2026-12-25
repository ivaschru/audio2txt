using System.Diagnostics;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using Org.BouncyCastle.Math.EC.Rfc8032;

namespace Audio2TXT;

// Владелец объекта держит тот же файл открытым на чтение без разрешения
// записи и удаления до CreateProcess. В очередь попадает только проверенный
// пакет. После перезапуска файлы с диска сами по себе не считаются доверенными.
internal sealed class UpdatePackage : IDisposable
{
    private readonly FileStream file;
    internal WindowsRelease Release { get; }
    private UpdatePackage(FileStream file, WindowsRelease release) => (this.file, Release) = (file, release);

    // Формат v1 общий с tools/SignWindowsUpdate.swift. SHA-256 в метаданных
    // GitHub сам по себе не доказывает авторство. Подписываем и номер беты,
    // чтобы нельзя было выдать прежнюю сборку за новую или стабильную.
    internal static byte[] Message(WindowsRelease release) =>
        Encoding.UTF8.GetBytes($"Audio2TXT Windows x64 v1\n{release.Tag}\n{release.FileName}\n{release.Digest?.ToLowerInvariant()}\n");

    internal static void VerifySignature(WindowsRelease release, byte[] signature, byte[] publicKey)
    {
        byte[] message = Message(release);
        if (signature.Length != Ed25519.SignatureSize || publicKey.Length != Ed25519.PublicKeySize ||
            !Ed25519.Verify(signature, 0, publicKey, 0, message, 0, message.Length))
            throw new InvalidDataException("Не удалось подтвердить подпись обновления Audio2TXT. Текущая версия сохранена.");
    }

    internal static async Task<UpdatePackage> Download(HttpClient client, WindowsRelease release,
        Version installed, int beta, byte[] publicKey, string directory, CancellationToken cancellation)
    {
        if (!release.NewerThan(installed, beta) || (beta == 0 && release.Beta != 0))
            throw new InvalidDataException("Версия или канал обновления не подходят.");
        if (release.Installer == null || release.Signature == null || release.Digest == null)
            throw new InvalidDataException("В выпуске нет подписанного обновления для Windows.");

        // Файл .sig содержит ровно 64 байта. Сначала проверяем подписанное
        // описание и лишь затем загружаем большой EXE без буферизации в памяти.
        using var response = await client.GetAsync(release.Signature, HttpCompletionOption.ResponseHeadersRead, cancellation);
        response.EnsureSuccessStatusCode();
        await response.Content.LoadIntoBufferAsync(Ed25519.SignatureSize, cancellation);
        VerifySignature(release, await response.Content.ReadAsByteArrayAsync(cancellation), publicKey);
        Directory.CreateDirectory(directory);
        string path = Path.Combine(directory, $"Audio2TXT-update-{Guid.NewGuid():N}.exe");
        FileStream? stream = null;
        try
        {
            await using (var output = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920, true))
            {
                await using var input = await client.GetStreamAsync(release.Installer, cancellation);
                await input.CopyToAsync(output, cancellation);
            }
            stream = File.OpenRead(path);
            var digest = Convert.ToHexStringLower(await SHA256.HashDataAsync(stream, cancellation));
            if (!string.Equals(digest, release.Digest, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Загруженное обновление повреждено. Текущая версия сохранена.");
            return new UpdatePackage(stream, release);
        }
        catch
        {
            stream?.Dispose();
            File.Delete(path);
            throw;
        }
    }

    internal string PathOnDisk => file.Name;

    internal void CheckFileVersion()
    {
        if (FileVersionInfo.GetVersionInfo(file.Name).FileVersion != Release.Version.ToString())
            throw new InvalidDataException("Версия установщика не совпадает с выпуском.");
    }

    // Вручную можно согласиться на разовое обновление без включения
    // автоматической установки. Занятый клиент в обоих режимах ждёт.
    internal static bool CanInstall(bool requested, bool automatic, bool foreground, bool recording,
        bool dictating, bool busy) =>
        (requested || automatic && !foreground) && !recording && !dictating && !busy;

    internal Process Launch() => Process.Start(new ProcessStartInfo(file.Name)
    {
        UseShellExecute = false, ArgumentList = { "/S", "/UPDATE" }
    }) ?? throw new IOException("Windows не запустила установщик.");

    // Запущенный NSIS может держать EXE до завершения перезапуска. В этом
    // случае очистку повторит новый экземпляр программы при обслуживании.
    internal static void RemoveUnused(string directory, string? keep = null)
    {
        if (!Directory.Exists(directory)) return;
        try
        {
            foreach (var path in Directory.EnumerateFiles(directory, "Audio2TXT-update-*.exe"))
            {
                string name = Path.GetFileNameWithoutExtension(path);
                if (path != keep && Guid.TryParseExact(name["Audio2TXT-update-".Length..], "N", out _))
                    Remove(path);
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static void Remove(string path)
    {
        try { File.Delete(path); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public void Dispose()
    {
        string path = file.Name;
        file.Dispose();
        Remove(path);
    }
}
