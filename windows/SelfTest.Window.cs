using System.Windows;
using System.Windows.Controls;

namespace Audio2TXT;

public partial class MainWindow
{
    // Проверяем именно упакованную разметку с её обработчиками WPF.
    // Окно измеряется без Show, чтобы Loaded не запускал обслуживание
    // и проверку обновлений. У профиля нет сеанса и пользовательских данных.
    internal static void CheckWindow()
    {
        var root = Directory.CreateTempSubdirectory("audio2txt-window-");
        try
        {
            var library = new Library(root.FullName);
            library.Preferences.SendUsage = false;
            var recording = new Recording { Title = "Тест фильтра", Duration = 4000,
                LocalEdited = true, Local = new Transcript(new() { ["one"] = "Иван" },
                [new Cue(0, 1000, "one", "Начало"), new Cue(2000, 3000, "one", "Ответ")]) };
            library.Add(recording);
            var window = new MainWindow(library);
            try
            {
                foreach (var theme in new[] { "Светлая", "Тёмная" })
                {
                    library.Preferences.Theme = theme;
                    App.Theme(library.Preferences);
                    var panel = (FrameworkElement)window.Content;
                    var size = new Size(window.MinWidth, window.MinHeight);
                    window.SyncButton.Visibility = Visibility.Visible;
                    window.ShowSync(true);
                    panel.Measure(size);
                    panel.Arrange(new Rect(size));
                    window.SyncRing.ApplyTemplate();
                    if (window.SyncRing.Template.FindName("Rotor", window.SyncRing) is not Canvas rotor ||
                        rotor.RenderTransformOrigin != new Point(.5, .5) ||
                        window.SyncRing.ActualWidth != 16 || window.SyncRing.ActualHeight != 16)
                        throw new InvalidDataException("Индикатор синхронизации смещён.");
                    window.ShowSync(false);
                }

                var args = new RoutedEventArgs();
                window.FindClick(window, args);
                window.Needle.Text = "ОТВЕТ";
                if (window.TranscriptRows.Items.Count != 1 || window.MatchCount.Text != "1 из 2")
                    throw new InvalidDataException("Поиск не отфильтровал вторую реплику.");
                window.NextMatch(window, args);
                window.EditClick(window, args);
                window.Draft.Text = "Поправка";
                // Первая буква убирает совпадение. Продолжение ввода всё
                // равно должно попасть во вторую реплику исходного документа.
                window.Draft.Text += " к ответу";
                window.EditClick(window, args);
                if (window.TranscriptRows.Items.Count != 2 ||
                    recording.Working!.Cues[0].Text != "Начало" || recording.Working.Cues[1].Text != "Поправка к ответу")
                    throw new InvalidDataException("Потеряна правка в отфильтрованной расшифровке.");
                window.RemoveLocal(recording);
                if (!recording.Removed || window.UndoTrash.Visibility != Visibility.Visible)
                    throw new InvalidDataException("Отмена удаления недоступна.");
                window.UndoTrashClick(window, args);
                if (window.Item != recording || new Library(root.FullName).Items.Single().Removed)
                    throw new InvalidDataException("После отмены запись осталась в корзине.");
            }
            finally
            {
                window.DetachDesktop();
                window.Close();
            }
        }
        finally { root.Delete(recursive: true); }
    }
}
