using System.Diagnostics;
using System.Net.Http;
using System.Security.Cryptography;

namespace Audio2TXT;

public partial class MainWindow
{
    // Держим проверанный файл открытым без разрешения на запись/замену
    // вплоть до CreateProcess. После скачивания окно может долго оставаться
    // активным, а запись или диктовка могут начаться в любой момент.
    private FileStream? stagedUpdate;
    private async Task StageUpdate(HttpClient client, WindowsRelease release)
    {
        var publisher = await Task.Run(() => Authenticode.Publisher(Environment.ProcessPath!));
        if (publisher == null)
        {
            Status("Доступна версия " + release.Version + ". Текущая сборка без доверенной подписи. Откройте выпуски в настройках.");
            return;
        }
        var dir = Directory.CreateDirectory(Path.Combine(library.Root, "Updates"));
        string path = Path.Combine(dir.FullName, $"Audio2TXT-{release.Version}-{Guid.NewGuid():N}.exe");
        FileStream? stream = null;
        try
        {
            await using (var output = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                await using var input = await client.GetStreamAsync(release.Installer);
                await input.CopyToAsync(output);
            }
            stream = File.OpenRead(path);
            var digest = Convert.ToHexStringLower(await SHA256.HashDataAsync(stream));
            if (!string.Equals(digest, release.Digest, StringComparison.OrdinalIgnoreCase) ||
                publisher != await Task.Run(() => Authenticode.Publisher(path)) ||
                FileVersionInfo.GetVersionInfo(path).FileVersion != release.Version.ToString())
                throw new InvalidDataException("Проверка обновления не пройдена. Текущая версия сохранена.");
            DropUpdate();
            stagedUpdate = stream;
            stream = null;
            Status("Версия " + release.Version + " установится, когда программа будет свободна в фоне.");
        }
        finally
        {
            stream?.Dispose();
            if (stagedUpdate?.Name != path) File.Delete(path);
        }
    }

    private void DropUpdate()
    {
        if (stagedUpdate == null) return;
        var path = stagedUpdate.Name;
        stagedUpdate.Dispose();
        stagedUpdate = null;
        File.Delete(path);
    }

    private bool TryInstallUpdate()
    {
        if (stagedUpdate == null) return false;
        try
        {
            var prefs = library.Preferences;
            if (!prefs.CheckUpdates || !prefs.InstallUpdates) { DropUpdate(); return false; }
            if (IsActive || OwnedWindows.Cast<System.Windows.Window>().Any(x => x.IsVisible) ||
                capture != null || dictation.Busy || busy.Count > 0 || updatingCloud || preparing ||
                login != null || isPlaying || editing != null || unsaved || importing || exiting) return false;
            using var setup = Process.Start(new ProcessStartInfo(stagedUpdate.Name)
            {
                UseShellExecute = false, ArgumentList = { "/S", "/UPDATE" }
            });
            stagedUpdate.Dispose();
            stagedUpdate = null;
            _ = Exit();
            return true;
        }
        catch (Exception ex)
        {
            stagedUpdate?.Dispose();
            stagedUpdate = null;
            Status("Не удалось установить обновление. " + ex.Message);
            return false;
        }
    }
}
