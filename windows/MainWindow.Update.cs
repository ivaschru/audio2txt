using System.Net.Http;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;

namespace Audio2TXT;

public partial class MainWindow
{
    // Номер канала и ключ зашиты в сам клиент. Ни лента, ни сервер
    // загрузок не могут выбрать другой ключ проверки.
    private static readonly byte[] UpdatePublicKey = Convert.FromBase64String(typeof(App).Assembly
        .GetCustomAttributes<AssemblyMetadataAttribute>().Single(a => a.Key == "WindowsUpdatePublicKey").Value!);
    private string UpdateDirectory => Path.Combine(library.Root, "Updates");
    private UpdatePackage? stagedUpdate;
    private CancellationTokenSource? updateRequest;
    private bool requestedUpdate;
    private string updateMessage = "";
    private TextBlock? updateLabel, lastCheckLabel;
    private Button? checkButton, cancelUpdateButton;

    private void DisplayUpdate(string message)
    {
        updateMessage = message;
        if (updateLabel != null) updateLabel.Text = message;
        if (checkButton != null)
        {
            checkButton.IsEnabled = !checking;
            checkButton.Content = stagedUpdate == null ? "Проверить обновления" : "Установить и перезапустить";
        }
        if (cancelUpdateButton != null)
            cancelUpdateButton.Visibility = updateRequest != null || stagedUpdate != null ? Visibility.Visible : Visibility.Collapsed;
        if (lastCheckLabel != null)
        {
            var prefs = library.Preferences;
            lastCheckLabel.Text = prefs.LastUpdateCheck is { } last
                ? $"Последняя проверка {last.LocalDateTime:g}" +
                    (prefs.CheckUpdates ? $"\nСледующая проверка с {last.AddDays(1).LocalDateTime:g}" : "")
                : "Проверок пока не было";
        }
    }

    private void DropUpdate()
    {
        updateRequest?.Cancel();
        updateRequest = null;
        stagedUpdate?.Dispose();
        stagedUpdate = null;
        requestedUpdate = false;
        DisplayUpdate("");
    }

    private async Task StageUpdate(HttpClient client, WindowsRelease release, bool requested, CancellationToken token)
    {
        DisplayUpdate($"Загружаем и проверяем {release.Display}…");
        // Сохраняем дополнительное требование Authenticode для клиента,
        // поставленного с подписью издателя. Для обычной беты независимо
        // от наличия сертификата обязательна подпись пакета Ed25519.
        var package = await UpdatePackage.Download(client, release, VersionNumber, BetaNumber,
            UpdatePublicKey, UpdateDirectory, token);
        try
        {
            await Task.Run(() =>
            {
                package.CheckFileVersion();
                var publisher = Authenticode.Publisher(Environment.ProcessPath!);
                if (publisher != null && publisher != Authenticode.Publisher(package.PathOnDisk))
                    throw new InvalidDataException("Издатель обновления отличается от установленного приложения.");
            }, token);
            token.ThrowIfCancellationRequested();
            var prefs = library.Preferences;
            if (exiting || !requested && !(prefs.CheckUpdates && prefs.InstallUpdates)) return;
            stagedUpdate = package;
            requestedUpdate = requested;
            DisplayUpdate($"Версия {release.Display} готова. Установим, когда приложение освободится и будет в фоне.");
        }
        finally
        {
            if (stagedUpdate != package) package.Dispose();
        }
    }

    // Вызов из таймера не должен закрыть активное окно. Явное нажатие
    // «Установить и перезапустить» снимает только ожидание ухода в фон.
    // Перед запуском не отдаём управление диспетчеру между проверкой
    // занятости и созданием процесса, чтобы не оборвать новую запись.
    private bool TryInstallUpdate(bool now = false)
    {
        if (stagedUpdate is not { } package) return false;
        var prefs = library.Preferences;
        bool automatic = prefs.CheckUpdates && prefs.InstallUpdates;
        if (!requestedUpdate && !automatic && !now) { DropUpdate(); return false; }
        if (!UpdatePackage.CanInstall(now, automatic || requestedUpdate, IsActive,
            capture != null, dictation.Busy, busy.Count > 0 || !localJobs.WhenIdle.IsCompleted ||
            updatingCloud || preparing || login != null || isPlaying || editing != null || unsaved ||
            importing || exiting || OwnedWindows.Cast<Window>().Any(x => x.IsVisible)))
        {
            if (now) DisplayUpdate("Дождитесь завершения работы. Обновление готово к установке.");
            return false;
        }
        try
        {
            using var setup = package.Launch();
            stagedUpdate = null;
            package.Dispose();
            _ = Exit();
            return true;
        }
        catch (Exception ex)
        {
            DropUpdate();
            DisplayUpdate("Не удалось установить обновление. " + ex.Message);
            return false;
        }
    }
}
