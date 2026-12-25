using System.Net.Http;
using System.Text.Json;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using Microsoft.Win32;

namespace Audio2TXT;

// Keep navigation inside the existing window. Selection, scroll position,
// playback and the current transcription survive a trip to Preferences.
public partial class MainWindow
{
    private int step;
    private bool returnToPreferences;
    private static readonly string[] Titles = ["Быстрый старт", "Добавь аудио", "Выбери, где расшифровать",
        "Забери текст", "Назначь клавишу диктовки"];
    private static readonly string[] Hints = [
        "За четыре подсказки покажем, где добавить аудио, расшифровать запись, экспортировать текст и настроить диктовку.",
        "Нажми «+» рядом с «Записи», чтобы добавить файл или начать запись на компьютере.",
        "После загрузки моделей компьютер распознаёт речь без интернета. В облако запись отправляется только по твоей команде.",
        "Меню «Экспорт» появится у готовой расшифровки. Выбери, нужны ли имена говорящих и таймкоды.",
        "Открой настройки шестерёнкой. В разделе «Диктовка» включи функцию и назначь сочетание. Для записи нужен доступ к микрофону."];
    private static readonly string[] Examples = ["Аудио  →  Расшифровка  →  Экспорт",
        "＋   Добавить из файла\n●   Начать запись на ПК", "На этом ПК     |     В облаке",
        "Копировать в буфер обмена\nКопировать TXT-файл\nСохранить в файл", "Настройки  →  Диктовка  →  Горячая клавиша"];

    private void HideStart(object sender, RoutedEventArgs e)
    {
        StartBar.Visibility = Visibility.Collapsed;
        library.Preferences.HideStart = true;
        library.SaveSettings();
    }

    private void OpenStart(object sender, RoutedEventArgs e)
    {
        returnToPreferences = SettingsView.IsVisible;
        BackToLibrary();
        step = 0;
        library.Preferences.SeenStart = true;
        library.SaveSettings();
        Tour.Visibility = Visibility.Visible;
        LibraryView.IsHitTestVisible = TopBar.IsHitTestVisible = false;
        DrawHint();
        NextHint.Focus();
    }

    private void DrawHint()
    {
        GuideNumber.Text = step == 0 ? "Знакомство с приложением" : $"Шаг {step} из 4";
        GuideTitle.Text = Titles[step];
        GuideBody.Text = Hints[step];
        GuideSample.Text = Examples[step];
        NextHint.Content = step == 4 ? "Готово" : "Далее";
        PreviousHint.Content = step == 0 ? "Пропустить" : "Назад";
        FrameworkElement? target = step switch
        { 1 => AddButton, 2 => ProcessingCard, 3 => ExportButton, 4 => SettingsButton, _ => null };
        Highlight.Visibility = Visibility.Collapsed;
        Guide.HorizontalAlignment = HorizontalAlignment.Center;
        Guide.Margin = new Thickness(0);
        if (target?.IsVisible != true) return;
        var top = target.TranslatePoint(new Point(), Tour);
        Highlight.Margin = new Thickness(top.X - 4, top.Y - 4, 0, 0);
        Highlight.Width = target.ActualWidth + 8;
        Highlight.Height = target.ActualHeight + 8;
        Highlight.Visibility = Visibility.Visible;
        Guide.HorizontalAlignment = step == 1 ? HorizontalAlignment.Right : HorizontalAlignment.Left;
        Guide.Margin = new Thickness(25, 0, 25, 0);
    }

    private void CloseStart(object sender, RoutedEventArgs e)
    {
        Tour.Visibility = Visibility.Collapsed;
        LibraryView.IsHitTestVisible = TopBar.IsHitTestVisible = true;
        if (returnToPreferences) ShowSettings();
        else AddButton.Focus();
    }
    private void NextStep(object sender, RoutedEventArgs e)
    {
        if (step == 4) CloseStart(sender, e);
        else { step++; DrawHint(); }
    }
    private void BackStep(object sender, RoutedEventArgs e)
    {
        if (step == 0) CloseStart(sender, e);
        else { step--; DrawHint(); }
    }

    private void WindowKeys(object sender, KeyEventArgs e)
    {
        if (assigning != null) { AssignKey(e); return; }
        if (e.Key == Key.Escape && Tour.IsVisible) CloseStart(sender, e);
        else if (e.Key == Key.Escape && SettingsView.IsVisible) BackToLibrary();
        else if (e.Key == Key.Escape && trashButton != null) CloseSwipe();
        else if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.W) Hide();
        else if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.Q) _ = Exit();
        else if (Tour.IsVisible) return;
        else if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.OemComma) ShowSettings();
        else if (LibraryView.IsVisible && Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.F && Text != null) FindClick(this, e);
        else if (LibraryView.IsVisible && editing != null && Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.Z) UndoEdit(this, e);
        else if (LibraryView.IsVisible && editing != null && Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.Y) RedoEdit(this, e);
        else if (LibraryView.IsVisible && e.Key == Key.Escape && SearchRow.IsVisible) HideFind(this, e);
        else if (LibraryView.IsVisible && e.Key == Key.Escape && editing != null) StopEditing();
        else if (LibraryView.IsVisible && e.Key == Key.F2) RenameClick(this, e);
        else return;
        e.Handled = true;
    }

    private Button? assigning;
    private void FinishAssignment()
    {
        if (assigning == null) return;
        assigning.Content = library.Preferences.DictationKey;
        assigning = null;
        dictation.Apply();
    }
    private void AssignKey(KeyEventArgs e)
    {
        e.Handled = true;
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (key == Key.Escape) { FinishAssignment(); return; }
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt or Key.LeftShift or Key.RightShift
            or Key.LWin or Key.RWin) return;
        try
        {
            var chord = new KeyGestureConverter().ConvertToInvariantString(new KeyGesture(key, Keyboard.Modifiers));
            var prefs = library.Preferences;
            string previous = prefs.DictationKey;
            prefs.DictationKey = chord!;
            FinishAssignment();
            // Keep the working shortcut if another application owns this key.
            if (prefs.Dictation && !dictation.Registered)
            {
                prefs.DictationKey = previous;
                dictation.Apply();
                ShowSettings(1);
            }
            else library.SaveSettings();
        }
        catch (NotSupportedException) { Status("Нажмите функциональную клавишу или сочетание с Ctrl или Alt."); }
    }

    private void BackToLibrary()
    {
        FinishAssignment();
        SettingsView.Visibility = Visibility.Collapsed;
        SettingsView.Content = null;
        TopBar.Visibility = LibraryView.Visibility = Visibility.Visible;
    }

    private const string LoginKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private void ShowSettings(int section = 0)
    {
        if (Tour.IsVisible) return;
        FinishAssignment();
        var prefs = library.Preferences;
        SettingsView.Visibility = Visibility.Visible;
        TopBar.Visibility = LibraryView.Visibility = Visibility.Collapsed;
        var outer = new DockPanel();
        var top = new DockPanel { Margin = new Thickness(16, 13, 16, 7) };
        var back = new Button { Content = "‹   К записям" };
        back.Click += (_, _) => BackToLibrary();
        top.Children.Add(back);
        top.Children.Add(new TextBlock { Text = "Настройки", FontWeight = FontWeights.SemiBold,
            FontSize = 19, Margin = new Thickness(10, 3, 0, 0) });
        DockPanel.SetDock(top, Dock.Top);
        outer.Children.Add(top);
        var sidebar = new ListBox { ItemsSource = new[] { "Основное", "Диктовка", "Словарь", "Обновления" },
            Width = 210, Padding = new Thickness(12), SelectedIndex = section };
        AutomationProperties.SetName(sidebar, "Разделы настроек");
        sidebar.SelectionChanged += (_, _) => { if (sidebar.SelectedIndex >= 0) ShowSettings(sidebar.SelectedIndex); };
        outer.Children.Add(sidebar);
        var body = new StackPanel { Margin = new Thickness(24, 6, 24, 24), MaxWidth = 650, HorizontalAlignment = HorizontalAlignment.Left };
        outer.Children.Add(new ScrollViewer { Content = body, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        SettingsView.Content = outer;
        TextBlock Line(string label, bool detail = false)
        {
            var line = new TextBlock { Text = label, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, detail ? 1 : 14, 0, 8),
                FontWeight = detail ? FontWeights.Normal : FontWeights.SemiBold };
            if (detail)
            {
                line.SetResourceReference(TextBlock.ForegroundProperty, "Secondary");
                line.SetResourceReference(TextBlock.FontSizeProperty, "SmallSize");
            }
            body.Children.Add(line);
            return line;
        }
        Button ActionButton(string title, RoutedEventHandler click)
        {
            var button = new Button { Content = title, HorizontalAlignment = HorizontalAlignment.Left };
            button.Click += click;
            body.Children.Add(button);
            return button;
        }
        CheckBox Toggle(string title, bool value, Action<bool> save)
        {
            var box = new CheckBox { Content = title, IsChecked = value, Margin = new Thickness(0, 15, 0, 8) };
            box.Click += (_, _) =>
            {
                try { save(box.IsChecked == true); library.SaveSettings(); }
                catch (Exception ex) { box.IsChecked = !box.IsChecked; Status(ex.Message); }
            };
            body.Children.Add(box);
            return box;
        }
        void Options(string label, string[] choices, int current, Action<int> save)
        {
            Line(label);
            var row = new WrapPanel();
            body.Children.Add(row);
            foreach (var (index, option) in choices.Index())
            {
                var button = new Button { Content = option };
                AutomationProperties.SetName(button, label + ", " + option);
                if (index == current) button.SetResourceReference(BackgroundProperty, "Selection");
                button.Click += (_, _) =>
                {
                    save(index);
                    library.SaveSettings();
                    foreach (Button b in row.Children) b.SetResourceReference(BackgroundProperty, b == button ? "Selection" : "Panel");
                };
                row.Children.Add(button);
            }
        }

        if (section == 0)
        {
            Options("Тема", ["Как в системе", "Светлая", "Тёмная"], prefs.Theme switch { "Светлая" => 1, "Тёмная" => 2, _ => 0 },
                i => { prefs.Theme = new[] { "Системная", "Светлая", "Тёмная" }[i]; App.Theme(prefs); });
            Options("Размер текста", ["Мелкий", "Стандартный", "Крупный"], prefs.TextSize <= 13 ? 0 : prefs.TextSize >= 17 ? 2 : 1,
                i => { prefs.TextSize = new[] { 13, 15, 18 }[i]; App.Theme(prefs); });
            using var run = Registry.CurrentUser.OpenSubKey(LoginKey);
            Toggle("Запускать при входе в Windows", run?.GetValue("Audio2TXT") != null, enabled =>
            {
                using var start = Registry.CurrentUser.CreateSubKey(LoginKey);
                if (enabled) start.SetValue("Audio2TXT", "\"" + Environment.ProcessPath + "\" --tray");
                else start.DeleteValue("Audio2TXT", false);
            });
            Toggle("Отправлять статистику", prefs.SendUsage, enabled => UsageStatistics.SetEnabled(prefs, enabled));
            Line("Считаем активные установки по дням, локальные расшифровки, диктовки и ошибки. Без аудио, текста и идентификаторов.", true);
            Toggle("Автодетект встреч", prefs.MeetingDetection, enabled => detection.Checked = enabled);
            var owner = account?.AccountId;
            Toggle("Синхронизировать автоматически", owner != null && prefs.AutoSyncAccounts.Contains(owner), enabled =>
            {
                if (owner == null || owner != account?.AccountId) return;
                if (enabled) prefs.AutoSyncAccounts.Add(owner);
                else prefs.AutoSyncAccounts.Remove(owner);
                _ = CheckAutoSync();
            }).IsEnabled = owner != null;
            Line(owner == null ? "Войдите в Audio2TXT, чтобы включить синхронизацию." :
                "При открытии библиотеки и каждые две минуты, пока она открыта, приложение синхронизирует тексты, названия, правки, словарь и общие настройки. Корзина общая и при ручной синхронизации. Аудио остаётся на компьютере.", true);
            int[] days = [0, 1, 7, 30, 365];
            Options("Хранить аудио после расшифровки", ["Бессрочно", "1 день", "7 дней", "30 дней", "365 дней"],
                Array.IndexOf(days, prefs.Retention), i => { prefs.Retention = days[i]; Maintenance(); Refresh(true); });
            Line("Удаляются только копии аудио в папке приложения. Расшифровка сохраняется.", true);
            ActionButton("Разрешения для записи…", (_, _) => SetupRecording());
            ActionButton("Быстрый старт", OpenStart);
            Line("Локальная расшифровка");
            Line(engine.IsReady ? "Модели готовы к работе без интернета." : "Для первой загрузки моделей нужен интернет.", true);
            ActionButton(engine.IsReady ? "Проверить модели" : "Загрузить модели", async (_, _) => await Prepare(false));
        }
        else if (section == 1)
        {
            Toggle("Включить офлайн-диктовку", prefs.Dictation, enabled => { prefs.Dictation = enabled; dictation.Apply(); });
            Line("Горячая клавиша");
            ActionButton(prefs.DictationKey, (sender, _) =>
            {
                dictation.SuspendShortcut();
                assigning = (Button)sender;
                assigning.Content = "Нажмите сочетание…";
            });
            Line("Нажмите кнопку и введите сочетание. Esc отменяет назначение.", true);
            Options("Способ запуска", ["Удерживать", "По нажатию"], prefs.HoldToDictate ? 0 : 1, i => prefs.HoldToDictate = i == 0);
            Toggle("Умное оформление", prefs.SmartFormatting, enabled =>
            {
                prefs.SmartFormatting = enabled;
                ShowSettings(1);
            });
            Line("После остановки диктовки оформляет списки и абзацы, убирает повторы и исправляет оговорки.", true);
            int[] minutes = [0, 1, 5, 30, -1];
            Options("Выгружать модели диктовки", ["Сразу", "Через минуту", "Через 5 минут", "Через 30 минут", "Всегда держать"],
                Array.IndexOf(minutes, prefs.DictationUnloadMinutes), i => { prefs.DictationUnloadMinutes = minutes[i]; dictation.Apply(); });
            Line("Диктовка вставляет текст в активное поле. Последний результат можно скопировать из меню Audio2TXT.", true);
            ActionButton("Скопировать последнюю диктовку", (_, _) => dictation.Copy()).IsEnabled = dictation.CanCopy;
            bool needsEditor = prefs.SmartFormatting && !engine.EditorReady;
            if (needsEditor && engine.DictationReady)
                Line("Пока модель не скачана, диктовка работает без оформления.", true);
            if (!engine.DictationReady || needsEditor)
                ActionButton(engine.DictationReady ? "Скачать модель оформления · 118 МБ" : "Подготовить диктовку",
                    async (_, _) =>
                    {
                        await Prepare(true);
                        if (SettingsView.Content == outer) ShowSettings(1);
                    });
            ActionButton("Разрешения для записи…", (_, _) => SetupRecording());
        }
        else if (section == 2)
        {
            void Editor(string title, string instructions, string value, Action<string> save)
            {
                Line(title);
                Line(instructions, true);
                var input = new TextBox { Text = value, MinHeight = 105, AcceptsReturn = true,
                    VerticalScrollBarVisibility = ScrollBarVisibility.Auto, TextWrapping = TextWrapping.Wrap };
                AutomationProperties.SetName(input, title);
                input.TextChanged += (_, _) =>
                {
                    try { save(input.Text); library.SaveSettings(); }
                    catch (Exception ex) { Status(ex.Message); }
                };
                body.Children.Add(input);
            }
            Editor("Точное написание", "Заменяет распознанные слова и фразы. По одной замене на строку, например: пул реквест = pull request.",
                prefs.ActiveDictionary.Spelling, value => prefs.ActiveDictionary.Spelling = value);

        }
        else
        {
            Line("Audio2TXT для Windows  ·  " + WindowsRelease.Label(VersionNumber, BetaNumber));
            CheckBox? install = null;
            Toggle("Проверять обновления автоматически", prefs.CheckUpdates, enabled =>
            {
                prefs.CheckUpdates = enabled;
                install!.IsEnabled = enabled;
                ChangeAutomaticUpdates(enabled);
            });
            install = Toggle("Устанавливать обновления автоматически", prefs.InstallUpdates, enabled =>
            {
                prefs.InstallUpdates = enabled;
                ChangeAutomaticUpdates(enabled);
            });
            install.IsEnabled = prefs.CheckUpdates;
            Line("Audio2TXT проверит подпись обновления и перезапустится в фоне, когда закончатся запись, диктовка и расшифровка.", true);
            lastCheckLabel = Line("", true);
            updateLabel = Line("", true);
            checkButton = ActionButton("Проверить обновления", async (_, _) =>
            {
                if (stagedUpdate != null) TryInstallUpdate(true);
                else await CheckVersion(true);
            });
            cancelUpdateButton = ActionButton("Отменить обновление", (_, _) => DropUpdate());
            DisplayUpdate(updateMessage);
            ActionButton("Открыть выпуски на GitHub", (_, _) => Cloud.Open(new Uri(ReleasePage)));
        }
    }

    private bool preparing;
    private async Task Prepare(bool voice)
    {
        if (preparing) return;
        preparing = true;
        try
        {
            if (voice) await engine.EnsureDictationAsync(library.Preferences.SmartFormatting);
            else await engine.EnsureReadyAsync(true);
            Status(voice ? "Диктовка готова." : "Модели проверены.");
        }
        catch (Exception ex) { Status(ex.Message); }
        finally { preparing = false; JobProgress.Visibility = Visibility.Collapsed; }
    }

    private void SetupRecording()
    {
        var dialog = Dialog("Настроить запись", out var panel);
        var state = new TextBlock { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 0, 0, 14) };
        panel.Children.Add(state);
        var check = new Button { Content = "Проверить звук ПК" };
        var signal = new TextBlock { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 8, 0, 6) };
        var meter = new ProgressBar { Height = 6, Maximum = 1, Margin = new Thickness(0, 0, 0, 12) };
        AutomationProperties.SetName(meter, "Уровень звука ПК");
        panel.Children.Add(check);
        panel.Children.Add(signal);
        panel.Children.Add(meter);
        SystemAudioProbe? probe = null;
        var timer = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromMilliseconds(100) };
        void StopCheck()
        {
            timer.Stop();
            probe?.Dispose();
            probe = null;
            meter.Value = 0;
        }
        dialog.Closed += (_, _) => StopCheck();
        dialog.Activated += (_, _) =>
        {
            using var devices = new NAudio.CoreAudioApi.MMDeviceEnumerator();
            bool mic = devices.HasDefaultAudioEndpoint(NAudio.CoreAudioApi.DataFlow.Capture, NAudio.CoreAudioApi.Role.Multimedia);
            bool audio = devices.HasDefaultAudioEndpoint(NAudio.CoreAudioApi.DataFlow.Render, NAudio.CoreAudioApi.Role.Multimedia);
            state.Text = (mic ? "Микрофон подключён." : "Подключите микрофон.") + " " +
                (audio ? "Проверка звука ПК не сохраняет аудио." : "Подключите наушники или динамики.");
            check.IsEnabled = audio;
            if (!audio) { StopCheck(); signal.Text = ""; }
        };
        check.Click += (_, _) =>
        {
            // Повторная проверка выбирает текущий выход после смены гарнитуры.
            StopCheck();
            try
            {
                probe = new SystemAudioProbe();
                signal.Text = "Включите звук в другом приложении.";
                timer.Start();
            }
            catch (Exception ex) { signal.Text = "Не удалось подключить звук ПК. " + ex.Message; }
            check.Content = "Проверить снова";
        };
        timer.Tick += (_, _) =>
        {
            if (probe == null) return;
            if (probe.Failure is string error)
            {
                StopCheck();
                signal.Text = "Проверка прервана. " + error;
                return;
            }
            float peak = probe.TakePeak();
            meter.Value = Math.Clamp((20 * Math.Log10(Math.Max(0.001, peak)) + 60) / 60, 0, 1);
            if (peak > 0.001) signal.Text = "Звук ПК есть";
        };
        var privacy = new Button { Content = "Доступ к микрофону" };
        privacy.Click += (_, _) => Cloud.Open(new Uri("ms-settings:privacy-microphone"));
        var sound = new Button { Content = "Устройства звука" };
        sound.Click += (_, _) => Cloud.Open(new Uri("ms-settings:sound"));
        panel.Children.Add(privacy);
        panel.Children.Add(sound);
        panel.Children.Add(new Button { Content = "Закрыть", IsCancel = true });
        dialog.ShowDialog();
    }

    private const string ReleasePage = WindowsRelease.Releases;
    private static Version VersionNumber => new(typeof(App).Assembly.GetName().Version!.ToString(3));
    private static readonly int BetaNumber = int.Parse(typeof(App).Assembly
        .GetCustomAttributes(typeof(System.Reflection.AssemblyMetadataAttribute), false)
        .Cast<System.Reflection.AssemblyMetadataAttribute>().Single(a => a.Key == "WindowsBeta").Value!);
    private bool checking;
    // Если проверка уже прошла сегодня, включение автоустановки всё
    // равно должно подхватить доступный выпуск на ближайшем тике таймера.
    private void ChangeAutomaticUpdates(bool enabled)
    {
        if (enabled) library.Preferences.LastUpdateCheck = null;
        else if (!requestedUpdate) DropUpdate();
        DisplayUpdate(updateMessage);
    }

    private async Task CheckVersion(bool manual)
    {
        var prefs = library.Preferences;
        if (checking || stagedUpdate != null || exiting ||
            !manual && (!prefs.CheckUpdates || prefs.LastUpdateCheck?.AddDays(1) > DateTimeOffset.UtcNow)) return;
        checking = true;
        using var request = new CancellationTokenSource(TimeSpan.FromMinutes(15));
        updateRequest = request;
        try
        {
            DisplayUpdate("Проверяем обновления…");
            using var client = new HttpClient();
            client.DefaultRequestHeaders.UserAgent.ParseAdd("Audio2TXT-Windows/" + VersionNumber);
            using var json = JsonDocument.Parse(await client.GetStringAsync(
                "https://api.github.com/repos/ivaschru/audio2txt/releases?per_page=100", request.Token));
            request.Token.ThrowIfCancellationRequested();
            var latest = WindowsRelease.Latest(json.RootElement, includeBeta: BetaNumber > 0);
            prefs.LastUpdateCheck = DateTimeOffset.UtcNow;
            library.SaveSettings();
            if (latest == null || !latest.NewerThan(VersionNumber, BetaNumber))
            {
                DisplayUpdate(latest == null ? "Нет выпусков для этого канала обновлений." : "Установлена актуальная версия.");
                return;
            }
            if (latest.Signature == null || latest.Installer == null)
            {
                DisplayUpdate($"Для версии {latest.Display} нет подписанного пакета. Текущая версия сохранена.");
                return;
            }
            DisplayUpdate($"Доступна версия {latest.Display}.");
            // Одна только автопроверка не даёт разрешения на установку.
            // Скрытую библиотеку не открываем поверх звонка или диктовки.
            if (!manual && !prefs.InstallUpdates)
            {
                Status(updateMessage + " Откройте настройки обновлений.");
                return;
            }
            if (manual && MessageBox.Show(this, $"Скачать версию {latest.Display} и установить в фоне, когда приложение освободится?",
                "Audio2TXT", MessageBoxButton.YesNo) != MessageBoxResult.Yes) return;
            await StageUpdate(client, latest, manual, request.Token);
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested)
        {
            DisplayUpdate(updateRequest == null ? "" : "Время ожидания обновления истекло. Повторите проверку.");
        }
        catch (Exception ex) { DisplayUpdate("Не удалось обновить Audio2TXT. " + ex.Message); }
        finally
        {
            updateRequest = null;
            checking = false;
            DisplayUpdate(updateMessage);
        }
    }
}
