using System.ComponentModel;
using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Automation;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Forms = System.Windows.Forms;
using Microsoft.Win32;

namespace Audio2TXT;

public partial class MainWindow : Window
{
    private readonly Library library;
    private readonly LocalEngine engine;
    private readonly Cloud cloud;
    private readonly Forms.ToolStripMenuItem detection;
    private readonly Forms.NotifyIcon tray;
    private readonly Forms.ToolStripMenuItem trayRecord;
    private readonly Forms.ToolStripMenuItem trayStatus;
    private readonly EventWaitHandle wake = new(false, EventResetMode.AutoReset, "Local\\Audio2TXT.Show");
    private readonly RegisteredWaitHandle showRequest;
    private readonly HashSet<Guid> busy = [];
    private readonly MediaPlayer player = new();
    private readonly PlaybackSeek scrub;
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(200) };
    private readonly DispatcherTimer online = new() { Interval = TimeSpan.FromSeconds(3) };
    private readonly Dictation dictation;
    private readonly MeetingDetector meetings;
    private readonly ICollectionView visible;
    private CancellationTokenSource? login;
    private CloudAccount? account;
    private AudioCapture? capture;
    private Recording? capturing;
    private CaptureWindow? captureWindow;
    private Recording? playing;
    private Transcript? displayedDocument;
    private bool isPlaying;
    private bool changingPlayer;
    private bool rendering;
    private bool exiting;
    private bool updatingCloud;
    private DateTimeOffset nextMaintenance;
    private readonly AutoSyncSchedule syncSchedule = new();
    private readonly Dictionary<Guid, CloudJob> quotes = [];
    private Recording? Item => Recordings.SelectedItem as Recording;
    private Transcript? Text => Item is { } item && TextMode.SelectedIndex == 1 ? item.Cabinet : Item?.Local ?? Item?.Cabinet;

    // Версия относится только к документу из кабинета, даже когда у той же
    // записи одновременно есть локальная автоматическая расшифровка.
    private bool Edited => Item is { ServerVersion: > 0 } item && ReferenceEquals(Text, item.Cabinet);

    internal MainWindow(Library library)
    {
        this.library = library;
        scrub = new(player.Pause, SeekTo, PlayWhenReady);
        engine = new LocalEngine(library.EngineDirectory);
        cloud = new Cloud(library.Root);
        account = cloud.Restore();
        library.SwitchAccount(account?.AccountId);
        InitializeComponent();
        var icon = Path.Combine(AppContext.BaseDirectory, "Resources", "Audio2TXT.ico");
        SpeakersBox.IsChecked = library.Preferences.Speakers;
        SpeakersBox.Click += (_, _) => { library.Preferences.Speakers = SpeakersBox.IsChecked == true; library.SaveSettings(); };
        StartBar.Visibility = library.Preferences.HideStart ? Visibility.Collapsed : Visibility.Visible;
        Deactivated += (_, _) => FinishAssignment();
        Activated += (_, _) => { if (library.Preferences.Theme == "Системная") App.Theme(library.Preferences); };
        SizeChanged += (_, _) => { if (Tour.IsVisible) DrawHint(); };
        engine.Changed += progress =>
        {
            JobProgress.Visibility = progress.Percent >= 100 ? Visibility.Collapsed : Visibility.Visible;
            JobProgress.Value = progress.Percent;
            Status($"{progress.Label}  {progress.Percent}%");
        };
        visible = CollectionViewSource.GetDefaultView(library.Items);
        visible.Filter = item => item is Recording { Removed: false } row && row.VisibleFor(account?.AccountId);
        visible.SortDescriptions.Add(new SortDescription(nameof(Recording.Created), ListSortDirection.Descending));
        Recordings.ItemsSource = visible;
        Recordings.SelectedIndex = 0;
        var menu = new Forms.ContextMenuStrip();
        trayRecord = new Forms.ToolStripMenuItem("Старт записи", null, (_, _) => _ = ToggleRecord());
        trayStatus = new Forms.ToolStripMenuItem("Показать статус записи", null, (_, _) => ShowCapture()) { Visible = false };
        menu.Items.Add(trayRecord);
        menu.Items.Add(trayStatus);
        menu.Items.Add("Открыть окно программы", null, (_, _) => ShowLibrary());
        var detect = detection = new Forms.ToolStripMenuItem("Автодетект встреч") { Checked = library.Preferences.MeetingDetection, CheckOnClick = true };
        detect.CheckedChanged += (_, _) => { library.Preferences.MeetingDetection = detect.Checked; library.SaveSettings(); };
        menu.Items.Add(detect);
        menu.Items.Add("Настройки…", null, (_, _) => { ShowLibrary(); ShowSettings(); });
        menu.Items.Add("Открыть папку записей", null, (_, _) => Explore(Directory.CreateDirectory(Path.Combine(library.Root, "Recordings")).FullName));
        menu.Items.Add("Скопировать последнюю диктовку", null, (_, _) => dictation?.Copy());
        menu.Items.Add("Закрыть Audio2TXT", null, (_, _) => _ = Exit());
        tray = new Forms.NotifyIcon
        {
            Icon = File.Exists(icon) ? new System.Drawing.Icon(icon) : System.Drawing.SystemIcons.Application,
            Text = "Audio2TXT",
            ContextMenuStrip = menu,
            Visible = true
        };
        tray.MouseClick += (_, e) =>
        {
            if (e.Button == Forms.MouseButtons.Left) menu.Show(Forms.Cursor.Position);
        };
        showRequest = ThreadPool.RegisterWaitForSingleObject(wake, (_, _) => Dispatcher.InvokeAsync(ShowLibrary), null, Timeout.Infinite, false);
        dictation = new Dictation(library.Preferences, engine, Status, () => capture is not null, library.SaveSettings);
        meetings = new MeetingDetector(library.Preferences, () => capture is not null || dictation.Busy, () => _ = ToggleRecord());
        timer.Tick += (_, _) => Tick();
        timer.Start();
        online.Tick += async (_, _) => await CloudTick();
        online.Start();
        // В том числе первое открытие, возврат из настроек и восстановление
        // из трея. У запуска с --tray библиотека ещё не видна.
        LibraryView.IsVisibleChanged += (_, _) => _ = CheckAutoSync();
        StateChanged += (_, _) => _ = CheckAutoSync();
        // При уходе в настройки и при закрытии окна в трей карточка исчезает
        // без смены выделения. На возврате только восстанавливаем шкалу.
        Detail.IsVisibleChanged += (_, e) =>
        {
            if ((bool)e.NewValue) Refresh(true);
            else if (playing != null) StopPlayer();
        };
        player.MediaOpened += (_, _) =>
        {
            // MediaPlayer открывает файл асинхронно. При первом переходе
            // до запуска звука применяем точное время только после открытия.
            if (scrub.TakePending() is { } position)
            {
                player.Position = position;
                if (isPlaying && !scrub.Dragging) player.Play();
            }
            SyncPlayer();
        };
        player.MediaFailed += (_, e) => { StopPlayer(); Status(e.ErrorException.Message); };
        player.MediaEnded += (_, _) => StopPlayer(keepFile: true);
        Closing += (_, e) => { if (!exiting) { e.Cancel = true; Hide(); } };
        Loaded += (_, _) =>
        {
            Maintenance();
            Refresh();
            if (!library.Preferences.SeenStart) OpenStart(this, new RoutedEventArgs());
            _ = CheckVersion(false);
        };
        Refresh();
    }

    private void ShowLibrary()
    {
        Show();
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        Activate();
    }

    private async Task Exit()
    {
        if (capture is not null && capturing is null) { ShowCapture(); return; }
        if (capture is not null) await ToggleRecord();
        if (dictation.Busy) await dictation.StopAsync();
        if (dictation.Busy) { Status("Дождитесь завершения диктовки."); return; }
        if (busy.Count > 0 || updatingCloud || preparing) { Status("Дождитесь сохранения текущей операции."); return; }
        exiting = true;
        timer.Stop();
        online.Stop();
        meetings.Dispose();
        dictation.Dispose();
        login?.Cancel();
        StopPlayer();
        tray.Dispose();
        showRequest.Unregister(null);
        wake.Dispose();
        Application.Current.Shutdown();
    }

    private void Status(string text) => StatusText.Text = text;

    private void Refresh(bool preserveExpansion = false)
    {
        if (rendering) return;
        rendering = true;
        try
        {
            var item = Item;
            AccountButton.Content = account?.Email ?? "Войти в Audio2TXT";
            Detail.Visibility = item is null ? Visibility.Collapsed : Visibility.Visible;
            Empty.Visibility = item is null ? Visibility.Visible : Visibility.Collapsed;
            if (item is null) return;
            var audio = library.Audio(item) is not null;
            var working = busy.Contains(item.Id);
            TitleText.Text = item.Title + (item.ServerId is not null ? "  ☁" : "");
            Player.Visibility = audio ? Visibility.Visible : Visibility.Collapsed;
            if (audio && playing is null && !scrub.Dragging)
            {
                // У импортированного файла длительность бывает неизвестна
                // до MediaOpened. Открытие без Play оставляет запись на паузе.
                if (item.Duration <= 0) OpenPlayer();
                else SetTimeline(TimeSpan.Zero, TimeSpan.FromMilliseconds(item.Duration));
            }
            LocalButton.IsEnabled = audio && !working;
            ProcessingCard.Visibility = audio || item.JobId != null ? Visibility.Visible : Visibility.Collapsed;
            CloudButton.Content = item.JobId == null ? "В облаке" : "Обновить статус";
            CloudButton.IsEnabled = (audio || item.JobId != null) && !working && !updatingCloud;
            RecognizePanel.Header = item.HasTranscript ? "Расшифровать заново" : "Расшифровать";
            if (!preserveExpansion) RecognizePanel.IsExpanded = !item.HasTranscript || item.JobId is not null;
            var quote = quotes.GetValueOrDefault(item.Id);
            QuoteButton.Visibility = quote is null ? Visibility.Collapsed : Visibility.Visible;
            QuoteButton.IsEnabled = !working;
            if (quote?.PriceKopecks is long price) QuoteButton.Content = $"Расшифровать за {price / 100m:0.##} ₽";
            TextControls.Visibility = item.HasTranscript ? Visibility.Visible : Visibility.Collapsed;
            TextMode.Visibility = item.Local is not null && item.Cabinet is not null && !Equivalent(item.Local, item.Cabinet)
                ? Visibility.Visible : Visibility.Collapsed;
            if (TextMode.SelectedIndex < 0 || item.Cabinet is null) TextMode.SelectedIndex = 0;
            if (item.Local is null && item.Cabinet is not null) TextMode.SelectedIndex = 1;
            UploadText.Visibility = item.Local is null || item.ServerId != null || item.AccountScope != null ? Visibility.Collapsed : Visibility.Visible;
            UploadText.IsEnabled = !working && CanUse(item);
            UpdateText();
            if (Recordings.Items.Count > 0) Recordings.Items.Refresh();
        }
        finally { rendering = false; }
    }

    private static bool Equivalent(Transcript first, Transcript second) =>
        first.Cues.SequenceEqual(second.Cues) &&
        first.Speakers.Count == second.Speakers.Count &&
        first.Speakers.All(x => second.Speakers.GetValueOrDefault(x.Key) == x.Value);

    private bool CanUse(Recording item) => item.VisibleFor(account?.AccountId);

    private void AccountChanged()
    {
        StopPlayer();
        library.SwitchAccount(account?.AccountId);
        quotes.Clear();
        _ = CheckAutoSync();
        visible.Refresh();
        if (Item == null && Recordings.Items.Count > 0) Recordings.SelectedIndex = 0;
        TextMode.SelectedIndex = Item?.Local == null ? 1 : 0;
        UpdateText();
    }

    private void Maintenance()
    {
        try { library.ExpireAudio(row => busy.Contains(row.Id) || playing == row); }
        catch (Exception ex) { Status("Не удалось очистить папку записи. " + ex.Message); }
    }
    private void Selected(object sender, SelectionChangedEventArgs e)
    {
        if (rendering) return;
        StopPlayer();
        TextMode.SelectedIndex = Item?.Local is not null ? 0 : 1;
        Refresh();
    }

    private void UpdateText()
    {
        var document = Text;
        if (ReferenceEquals(displayedDocument, document)) return;
        displayedDocument = document;
        TranscriptRows.ItemsSource = document is null ? null : ReadingParagraph.From(document, Edited).ToArray();
    }

    private void TextModeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!rendering && TranscriptRows is not null) UpdateText();
    }

    private async Task Work(Recording item, Func<Task> work)
    {
        if (!busy.Add(item.Id)) return;
        Refresh(true);
        try { await work(); }
        catch (Exception ex) { Status(ex.Message); }
        finally { busy.Remove(item.Id); Refresh(true); }
    }

    private void AddClick(object sender, RoutedEventArgs e) => Menu((Button)sender,
        ("Добавить из файла", () => _ = Import()),
        (capture is null ? "Начать запись" : "Остановить запись", () => _ = ToggleRecord()));

    private async Task Import()
    {
        var dialog = new OpenFileDialog
        {
            Multiselect = true,
            Filter = "Аудио и видео|*.wav;*.mp3;*.m4a;*.aac;*.flac;*.ogg;*.opus;*.webm;*.mp4;*.mov;*.mkv;*.caf;*.aiff|Все файлы|*.*"
        };
        if (dialog.ShowDialog(this) != true) return;
        try
        {
            foreach (var path in dialog.FileNames) Recordings.SelectedItem = await library.ImportAsync(path);
            Status("Добавлено файлов в библиотеку – " + dialog.FileNames.Length);
        }
        catch (Exception error) { Status(error.Message); }
    }

    private async void EmptyRecordClick(object sender, RoutedEventArgs e) => await ToggleRecord();

    private async Task ToggleRecord()
    {
        if (capture is { } current && capturing is { } item)
        {
            ShowCapture();
            capturing = null;
            EmptyRecord.IsEnabled = false;
            trayRecord.Enabled = false;
            trayRecord.Text = "Сохранение записи…";
            captureWindow?.Saving(0);
            try
            {
                var recording = await current.StopAsync(new Progress<int>(p => captureWindow?.Saving(p)));
                item.AudioName = Path.GetFileName(recording);
                item.Duration = (int)Math.Min(int.MaxValue, current.Elapsed.TotalMilliseconds);
                library.Add(item);
                ShowLibrary();
                Recordings.SelectedItem = item;
                Status(current.Failure is null ? "Запись сохранена." : "Запись сохранена до сбоя аудиоустройства.");
            }
            catch (Exception error) { Status(error.Message + " Папка записи: " + library.Folder(item)); }
            finally
            {
                captureWindow?.ForceClose();
                capture = null;
                trayStatus.Visible = false;
                trayRecord.Enabled = true;
                EmptyRecord.Content = "Старт записи";
                EmptyRecord.IsEnabled = true;
                Refresh();
            }
            return;
        }
        if (capture is not null || dictation.Busy) return;
        var now = DateTimeOffset.Now;
        var created = new Recording { Created = now, Title = $"Запись на Windows · {now:dd.MM.yyyy HH:mm}" };
        capture = new AudioCapture(library.Folder(created), systemAudio: true);
        capturing = created;
        try { await capture.StartAsync(); EmptyRecord.Content = "Остановить запись"; ShowCapture(); trayStatus.Visible = true; }
        catch (Exception ex) { capture = null; capturing = null; Status("Не удалось открыть аудиовход или выход. " + ex.Message); ShowLibrary(); SetupRecording(); }
    }

    private void ShowCapture()
    {
        if (capture is null) return;
        if (captureWindow is null)
        {
            captureWindow = new CaptureWindow(capture, () => _ = ToggleRecord());
            captureWindow.Closed += CaptureClosed;
        }
        captureWindow.Show();
    }
    private void CaptureClosed(object? sender, EventArgs e) => captureWindow = null;

    private void Tick()
    {
        if (capture is { } active && capturing is not null)
        {
            active.CheckDevices();
            var label = active.Elapsed.ToString(@"hh\:mm\:ss");
            trayRecord.Text = $"Остановить запись ({label})";
            tray.Text = $"Audio2TXT · запись {label}";
            captureWindow?.UpdateLevels();
            if (active.Failure is not null) _ = ToggleRecord();
        }
        else if (capture is null) { tray.Text = "Audio2TXT"; trayRecord.Text = "Старт записи"; }
        if (isPlaying) SyncPlayer();
    }

    private void SyncPlayer()
    {
        // Тик раз в 200 мс не должен возвращать ползунок на позицию паузы.
        if (playing is null || scrub.Dragging || scrub.Pending.HasValue) return;
        if (player.NaturalDuration.HasTimeSpan)
        {
            var duration = player.NaturalDuration.TimeSpan;
            SetTimeline(player.Position, duration);
            if (playing.Duration <= 0)
            {
                playing.Duration = (int)Math.Min(int.MaxValue, duration.TotalMilliseconds);
                library.Save();
            }
        }
    }

    private void SetTimeline(TimeSpan position, TimeSpan duration)
    {
        changingPlayer = true;
        Seek.Maximum = duration.TotalSeconds;
        Seek.Value = position.TotalSeconds;
        changingPlayer = false;
        PlayTime.Text = Clock(position) + " / " + Clock(duration);
    }

    private static string Clock(TimeSpan time) => time.TotalHours < 1 ? time.ToString(@"mm\:ss")
        : (int)time.TotalHours + time.ToString(@"\:mm\:ss");

    private void StopPlayer(bool keepFile = false)
    {
        scrub.Reset();
        if (keepFile) { player.Pause(); player.Position = TimeSpan.Zero; }
        else { player.Close(); playing = null; }
        isPlaying = false;
        PlayButton.Content = "Воспроизвести";
        SetTimeline(TimeSpan.Zero, keepFile ? TimeSpan.FromSeconds(Seek.Maximum) : TimeSpan.Zero);
    }
    private bool OpenPlayer()
    {
        if (Item is not { } item || library.Audio(item) is not { } path) return false;
        if (playing != item) { player.Open(new Uri(path)); playing = item; }
        return true;
    }
    private void PlayClick(object sender, RoutedEventArgs e)
    {
        if (!OpenPlayer()) return;
        if (isPlaying) player.Pause(); else PlayWhenReady();
        isPlaying = !isPlaying;
        PlayButton.Content = isPlaying ? "Пауза" : "Воспроизвести";
    }

    private void PlayWhenReady()
    {
        // Если пользователь нажал Play сразу после перемотки, не проигрываем
        // начало записи, пока MediaOpened готовит выбранную позицию.
        if (!scrub.Pending.HasValue) player.Play();
    }

    private void SeekChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (changingPlayer) return;
        var position = TimeSpan.FromSeconds(e.NewValue);
        PlayTime.Text = Clock(position) + " / " + Clock(TimeSpan.FromSeconds(Seek.Maximum));
        scrub.Change(position);
    }

    private void SeekStarted(object sender, DragStartedEventArgs e) => scrub.Begin(isPlaying);

    private void SeekCompleted(object sender, DragCompletedEventArgs e)
    {
        scrub.Finish(TimeSpan.FromSeconds(Seek.Value), e.Canceled);
        if (e.Canceled)
        {
            // Снятие захвата мыши до первого запуска тоже отменяет превью.
            SetTimeline(scrub.Pending ?? player.Position, TimeSpan.FromSeconds(Seek.Maximum));
        }
    }

    private void SeekTo(TimeSpan position)
    {
        if (playing is null && !OpenPlayer()) return;
        if (player.NaturalDuration.HasTimeSpan) player.Position = position;
        else scrub.Pending = position;
    }
    private void TimeClick(object sender, RoutedEventArgs e)
    {
        var button = (Button)sender;
        if (TranscriptRows.ContainerFromElement(button) is ListBoxItem row) row.IsSelected = true;
        JumpToCue((Cue)button.DataContext);
    }

    // У кнопки контекст Segment. Двойной щелчок и Enter на ней
    // уже обрабатываются кнопкой и не должны повторять переход.
    private void CueClick(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource is FrameworkElement { DataContext: ReadingParagraph paragraph })
            JumpToCue(paragraph.Segment);
    }

    private void CueKey(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter && e.OriginalSource is ListBoxItem { DataContext: ReadingParagraph paragraph })
            JumpToCue(paragraph.Segment);
    }

    private void JumpToCue(Cue cue)
    {
        if (OpenPlayer())
        {
            SeekTo(TimeSpan.FromMilliseconds(cue.Start));
            PlayWhenReady();
            isPlaying = true;
            PlayButton.Content = "Пауза";
        }
    }

    private async void LocalClick(object sender, RoutedEventArgs e)
    {
        if (Item is not { } item || library.Audio(item) is not { } audio) return;
        var speakers = SpeakersBox.IsChecked == true;
        await Work(item, async () =>
        {
            Status(engine.IsReady ? "Расшифровка на компьютере…" : "Загрузка локального движка и моделей…");
            Transcript document;
            try { document = await engine.RecognizeAsync(audio, speakers); }
            finally { JobProgress.Visibility = Visibility.Collapsed; }
            item.Local = document;
            item.Duration = document.DurationMs > 0 ? document.DurationMs : Math.Max(item.Duration, document.Cues.Select(x => x.End).DefaultIfEmpty().Max());
            item.Transcribed = DateTimeOffset.Now;
            library.Save();
            if (Item == item) TextMode.SelectedIndex = 0;
            if (Item == item) RecognizePanel.IsExpanded = false;
            Status("Расшифровка сохранена.");
        });
    }

    private void RenameClick(object sender, RoutedEventArgs e)
    {
        if (Item is not { } item) return;
        var field = new TextBox { Text = item.Title, Margin = new Thickness(0, 0, 0, 12), MaxLength = 160 };
        AutomationProperties.SetName(field, "Название записи");
        var dialog = Dialog("Название записи", out var panel);
        panel.Children.Add(field);
        var save = new Button { Content = "Сохранить", IsDefault = true };
        save.Click += (_, _) => { if (!string.IsNullOrWhiteSpace(field.Text)) dialog.DialogResult = true; };
        panel.Children.Add(save);
        field.SelectAll();
        dialog.Loaded += (_, _) => { Keyboard.Focus(field); field.SelectAll(); };
        dialog.PreviewKeyDown += (_, e) => { if (e.Key == Key.Escape) dialog.DialogResult = false; };
        if (dialog.ShowDialog() != true) return;
        item.Title = field.Text.Trim();
        library.Save();
        Refresh(true);
    }

    private void AccountClick(object sender, RoutedEventArgs e)
    {
        if (account is not { } current) { _ = SignIn(); return; }
        int count = library.Items.Count(x => !x.Removed && !x.CloudDeleted && x.Local != null &&
            x.AccountScope == null && x.ServerId == null && x.JobId == null);
        Menu(AccountButton, ("Перейти в кабинет", () => Cloud.Open(cloud.Cabinet)),
            ("Загрузить из кабинета", () => _ = Sync(true, false)),
            ($"Загрузить в облако ({count})", () => _ = Sync(false, true)),
            ("Выйти", () => _ = SignOut(current)));
    }

    private async Task SignIn()
    {
        login?.Cancel();
        var attempt = new CancellationTokenSource();
        login = attempt;
        Status("Завершите вход в браузере.");
        try { account = await cloud.LoginAsync(attempt.Token); AccountChanged(); Status("Вход выполнен."); }
        catch (OperationCanceledException) { if (login == attempt) Status("Вход не завершён."); }
        catch (Exception error) { Status(error.Message); }
        finally { if (login == attempt) login = null; attempt.Dispose(); Refresh(true); }
    }

    private async Task SignOut(CloudAccount current)
    {
        if (updatingCloud || busy.Count > 0) { Status("Дождитесь завершения облачной операции."); return; }
        try { await cloud.LogoutAsync(current); account = null; AccountChanged(); Status("Вышли из аккаунта."); }
        catch (Exception error) { Status(error.Message); }
        Refresh(true);
    }

    private async void CloudClick(object sender, RoutedEventArgs e)
    {
        if (account is not { } current) { await SignIn(); return; }
        if (Item?.JobId != null) { await CloudTick(); return; }
        if (Item is not { } item || !CanUse(item) || library.Audio(item) is not { } audio) return;
        var speakers = SpeakersBox.IsChecked == true;
        await Work(item, async () =>
        {
            item.JobId = await CloudAudio.UploadAsync(audio, wave =>
            {
                Status("Извлекаем звуковую дорожку…");
                return engine.ExtractAudioAsync(audio, wave);
            }, path =>
            {
                Status("Загрузка записи…");
                return cloud.UploadAsync(path, item, speakers, current, x => Status($"Загрузка записи {x:P0}"));
            });
            item.AccountId = current.AccountId;
            library.Save();
            Status("Запись отправлена. Проверяем состояние обработки.");
        });
    }

    private async void ConfirmQuoteClick(object sender, RoutedEventArgs e)
    {
        if (account is not { } current || Item is not { JobId: { } id } item ||
            !CanUse(item) || !quotes.ContainsKey(item.Id)) return;
        await Work(item, async () =>
        {
            await cloud.StartAsync(id, current);
            quotes.Remove(item.Id);
            Status("Запись в очереди.");
        });
    }

    private async void UploadTextClick(object sender, RoutedEventArgs e)
    {
        if (account is not { } current) { await SignIn(); return; }
        if (Item is not { Local: not null } item || !CanUse(item)) return;
        await Work(item, async () => { await Push(item, current); Status("Текст доступен в кабинете."); });
    }

    private async Task Push(Recording item, CloudAccount current)
    {
        var entry = await cloud.SaveAsync(item, current);
        var document = await cloud.DocumentAsync(entry.Id, current);
        Accept(document, current, item);
    }

    private void Accept(CloudDocument value, CloudAccount current, Recording? item)
    {
        var entry = value.Entry;
        item ??= new Recording { AccountScope = current.AccountId, Title = entry.Title, Created = DateTimeOffset.UnixEpoch.AddSeconds(entry.Created) };
        if (item.Removed) return;
        item.AccountId = current.AccountId;
        item.ApplyRecordedAt(entry);
        if (item.AccountScope != null) item.Title = entry.Title;
        if (item.JobId == entry.Id) { item.Transcribed = DateTimeOffset.Now; item.JobId = null; }
        item.ServerId = entry.Id;
        item.ServerVersion = entry.Version;
        item.Cabinet = value.Document;
        item.CloudAudio = entry.Audio;
        item.CloudDeleted = false;
        item.Duration = Math.Max(item.Duration, entry.Duration);
        if (library.Items.Contains(item)) library.Save(); else library.Add(item);
    }

    private bool AutoSyncVisible => LibraryView.IsVisible && WindowState != WindowState.Minimized &&
        account is { } current && library.Preferences.AutoSyncAccounts.Contains(current.AccountId);

    private Task CheckAutoSync() =>
        syncSchedule.TryStart(DateTimeOffset.UtcNow, AutoSyncVisible, updatingCloud)
            ? Sync(true, true, true) : Task.CompletedTask;

    private async Task Sync(bool pull, bool push, bool automatic = false)
    {
        if (updatingCloud || account is not { } current) return;
        updatingCloud = true;
        try
        {
            if (pull)
            {
                // Reconcile missing links only after reading every page.
                // A failed request never invalidates a local cached text.
                var present = new HashSet<string>();
                string? after = null;
                while (true)
                {
                    if (automatic && !AutoSyncVisible) return;
                    var page = (await cloud.EntriesAsync(current, after)).Entries;
                    foreach (var listed in page)
                    {
                        // Прерываем автоматический обход между запросами.
                        // Неполный список нельзя использовать для удаления связей.
                        if (automatic && !AutoSyncVisible) return;
                        var entry = listed;
                        present.Add(entry.Id);
                        var item = library.Items.FirstOrDefault(x => CanUse(x) && (x.ServerId == entry.Id || x.JobId == entry.Id))
                            ?? library.Items.FirstOrDefault(x => x.Id == entry.LocalId && CanUse(x));
                        if (item is { Removed: true } || item is not null && busy.Contains(item.Id)) continue;
                        // Версия относится к тексту. Дату передаём и принимаем
                        // даже для уже загруженной версии, без запроса документа.
                        if (item?.MissingDate(entry) is double date)
                        {
                            entry = await cloud.SetRecordedAtAsync(entry.Id, date, current);
                            if (item.Removed || busy.Contains(item.Id)) continue;
                        }
                        item?.ApplyRecordedAt(entry);
                        if (item?.ServerId == entry.Id && item?.ServerVersion == entry.Version && item?.Cabinet is not null)
                        {
                            item.CloudAudio = entry.Audio;
                            continue;
                        }
                        var document = await cloud.DocumentAsync(entry.Id, current);
                        if (item is not null && (item.Removed || busy.Contains(item.Id))) continue;
                        Accept(document, current, item);
                    }
                    if (page.Count == 0) break;
                    after = page[^1].Id;
                }
                foreach (var row in library.Items.Where(row => !row.Removed && CanUse(row) && !busy.Contains(row.Id)))
                    if (row.ServerId is string serverId && !present.Contains(serverId)) row.Detach();
                library.Save();
                if (Item == null && Recordings.Items.Count > 0) Recordings.SelectedIndex = 0;
            }
            if (push)
            {
                var candidates = library.Items.Where(x => !x.Removed && !x.CloudDeleted && x.Local is not null &&
                    CanUse(x) && x.AccountScope == null && x.ServerId is null && x.JobId is null).ToArray();
                foreach (var item in candidates)
                {
                    if (automatic && !AutoSyncVisible) return;
                    if (item.Removed || item.ServerId != null || item.JobId != null || item.CloudDeleted || !busy.Add(item.Id)) continue;
                    try { await Push(item, current); }
                    finally { busy.Remove(item.Id); }
                }
            }
            if (!automatic) Status("Синхронизация завершена.");
        }
        catch (Exception ex) { if (!automatic) Status(ex.Message); }
        finally { updatingCloud = false; Refresh(true); }
    }

    private async Task CloudTick()
    {
        if (DateTimeOffset.Now >= nextMaintenance)
        {
            nextMaintenance = DateTimeOffset.Now.AddMinutes(1);
            Maintenance();
            Refresh(true);
        }
        if (updatingCloud || account is not { } current) return;
        // Опрос уже отправленных заданий не зависит от автосинхронизации.
        if (!library.Items.Any(x => !x.Removed && x.JobId != null && CanUse(x)))
        {
            await CheckAutoSync();
            return;
        }
        updatingCloud = true;
        try
        {
            foreach (var item in library.Items.Where(x => !x.Removed && x.JobId is not null && CanUse(x)).ToArray())
            {
                if (!busy.Add(item.Id)) continue;
                try
                {
                    var job = await cloud.JobAsync(item.JobId!, current);
                    if (job.State == "done")
                    {
                        Accept(await cloud.DocumentAsync(job.JobId, current), current, item);
                        quotes.Remove(item.Id);
                        Status("Облачная расшифровка готова.");
                    }
                    else if (job.State == "priced") quotes[item.Id] = job;
                    else if (job.State is "failed" or "cancelled")
                    {
                        item.JobId = null;
                        quotes.Remove(item.Id);
                        library.Save();
                        Status(job.Message ?? "Облачная расшифровка не завершена.");
                    }
                }
                catch (Exception ex) { if (Item == item) Status(ex.Message); }
                finally { busy.Remove(item.Id); }
            }
        }
        finally { updatingCloud = false; Refresh(true); }
        await CheckAutoSync();
    }

    private void DetailMenu(object sender, RoutedEventArgs e) { if (Item is { } item) Menu((Button)sender, Actions(item)); }
    private void RecordingMenu(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource is DependencyObject source &&
            ItemsControl.ContainerFromElement(Recordings, source) is ListBoxItem row &&
            row.DataContext is Recording item)
        {
            Recordings.SelectedItem = item;
            Menu(row, Actions(item));
            e.Handled = true;
        }
    }
    private (string, Action)[] Actions(Recording item)
    {
        var actions = new List<(string, Action)> { ("Переименовать", () => RenameClick(this, new RoutedEventArgs())) };
        if (library.Audio(item) is { } path) actions.Add(("Показать аудио в Проводнике", () => Explore(path, select: true)));
        if (account != null && item.ServerId is { } id && CanUse(item))
        {
            actions.Add(("Открыть в кабинете", () => Cloud.Open(cloud.Editor(id))));
            if (account is not null && !busy.Contains(item.Id))
            {
                if (item.CloudAudio && library.Audio(item) is null) actions.Add(("Скачать аудио", () => _ = Download(item)));
                actions.Add(("Удалить из кабинета…", () => _ = RemoveCloud(item, false)));
                actions.Add(("Удалить с ПК и из кабинета…", () => _ = RemoveCloud(item, true)));
            }
        }
        if (!busy.Contains(item.Id)) actions.Add(("Удалить с ПК", () => RemoveLocal(item)));
        return actions.ToArray();
    }

    private async Task Download(Recording item)
    {
        if (account is not { } current || item.ServerId is not { } id || !CanUse(item)) return;
        await Work(item, async () =>
        {
            var folder = Directory.CreateDirectory(library.Folder(item)).FullName;
            var path = Path.Combine(folder, "Cabinet.mp3");
            try
            {
                await cloud.DownloadAsync(id, path + ".tmp", current);
                File.Move(path + ".tmp", path, overwrite: true);
                item.AudioName = Path.GetFileName(path);
                library.Save();
                Status("Аудио скачано.");
            }
            finally { File.Delete(path + ".tmp"); }
        });
    }

    private void RemoveLocal(Recording item)
    {
        if (playing == item) StopPlayer();
        library.SetRemoved(item, true);
        visible.Refresh();
        if (Item is null && Recordings.Items.Count > 0) Recordings.SelectedIndex = 0;
        Status("Запись перемещена в «Недавно удалённые».");
        Refresh();
    }

    private async Task RemoveCloud(Recording item, bool alsoLocal)
    {
        if (account is not { } current || item.ServerId is not { } id || !CanUse(item)) return;
        if (MessageBox.Show(this, $"Удалить «{item.Title}» из кабинета вместе с облачным аудио?",
            "Удаление записи", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return;
        await Work(item, async () =>
        {
            await cloud.RemoveAsync(id, current);
            item.Detach();
            library.Save();
            if (alsoLocal) RemoveLocal(item); else Status("Запись удалена из кабинета.");
        });
    }

    private void RemovedClick(object sender, RoutedEventArgs e)
    {
        var dialog = Dialog("Недавно удалённые", out var panel);
        var list = new ListBox { DisplayMemberPath = "TrashLabel", MaxHeight = 300, MinHeight = 76 };
        void Reload() => list.ItemsSource = library.Items.Where(x => x.Removed && !x.Purged && CanUse(x)).ToArray();
        Reload();
        panel.Children.Add(new TextBlock { Text = "Записи можно восстановить в течение 7 дней.", TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0,0,0,10) });
        panel.Children.Add(list);
        var restore = new Button { Content = "Восстановить" };
        var purge = new Button { Content = "Удалить навсегда" };
        panel.Children.Add(new WrapPanel { Children = { restore, purge }, Margin = new Thickness(0, 10, 0, 0) });
        restore.Click += (_, _) =>
        {
            if (list.SelectedItem is not Recording item) return;
            try { library.SetRemoved(item, false); } catch (Exception ex) { Status(ex.Message); Reload(); return; }
            visible.Refresh();
            Recordings.SelectedItem = item;
            Reload();
        };
        purge.Click += (_, _) =>
        {
            if (list.SelectedItem is not Recording item ||
                MessageBox.Show(dialog, $"Удалить локальную копию «{item.Title}» навсегда?",
                    "Удаление с ПК", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return;
            try { library.RemoveForever(item); } catch (Exception ex) { Status(ex.Message); }
            Reload();
        };
        dialog.ShowDialog();
    }

    private void ExportClick(object sender, RoutedEventArgs e)
    {
        if (Text is not { } text || Item is not { } item) return;
        var settings = library.Preferences;
        var edited = Edited;
        var menu = new ContextMenu { PlacementTarget = (Button)sender, Placement = PlacementMode.Bottom };
        void Toggle(string title, bool initial, Action<bool> update)
        {
            var option = new MenuItem { Header = title, IsCheckable = true, StaysOpenOnClick = true, IsChecked = initial };
            option.Click += (_, _) => { update(option.IsChecked); library.SaveSettings(); };
            menu.Items.Add(option);
        }
        void Add(string label, Action action)
        {
            var option = new MenuItem { Header = label };
            option.Click += (_, _) => { try { action(); } catch (Exception ex) { Status(ex.Message); } };
            menu.Items.Add(option);
        }
        string Plain() => TranscriptExport.Plain(text, settings.ExportNames, settings.ExportTimes, edited);
        Toggle("Имена говорящих", settings.ExportNames, value => settings.ExportNames = value);
        Toggle("Таймкоды в тексте", settings.ExportTimes, value => settings.ExportTimes = value);
        menu.Items.Add(new Separator());
        foreach (var ext in new[] { "txt", "docx", "pdf", "csv", "json", "srt", "vtt" })
            Add(ext.ToUpperInvariant(), () =>
            {
                var save = new SaveFileDialog { Filter = $"{ext.ToUpperInvariant()}|*.{ext}", DefaultExt = ext,
                    FileName = SafeName(item.Title) + "." + ext };
                if (save.ShowDialog(this) == true)
                    TranscriptExport.Save(save.FileName, text, item.Title, settings.ExportNames, settings.ExportTimes, edited);
            });
        menu.Items.Add(new Separator());
        Add("Копировать в буфер обмена", () => { Clipboard.SetText(Plain()); Status("Текст скопирован."); });
        Add("Копировать путь к TXT-файлу", () =>
        {
            Clipboard.SetText(library.SaveText(item, Plain()));
            Status("Путь к TXT-файлу скопирован.");
        });
        menu.IsOpen = true;
    }

    private static string SafeName(string name) =>
        string.Concat(name.Select(c => Path.GetInvalidFileNameChars().Contains(c) ? '_' : c)).TrimEnd('.', ' ');

    private void SettingsClick(object sender, RoutedEventArgs e) => ShowSettings();
    private Window Dialog(string title, out StackPanel panel)
    {
        panel = new StackPanel { Margin = new Thickness(18) };
        return new Window { Owner = this, Style = (Style)Application.Current.FindResource(typeof(Window)), Title = title, Content = panel, Width = 430, SizeToContent = SizeToContent.Height,
            WindowStartupLocation = WindowStartupLocation.CenterOwner, ResizeMode = ResizeMode.NoResize };
    }

    private static void Menu(FrameworkElement owner, params (string Title, Action Action)[] actions)
    {
        var menu = new ContextMenu { PlacementTarget = owner, Placement = PlacementMode.Bottom };
        foreach (var item in actions)
        {
            var entry = new MenuItem { Header = item.Title };
            entry.Click += (_, _) => item.Action();
            menu.Items.Add(entry);
        }
        if (menu.Items.Count > 0) menu.IsOpen = true;
    }

    private static void Explore(string path, bool select = false)
    {
        var info = new ProcessStartInfo("explorer.exe");
        info.ArgumentList.Add(select ? "/select," + path : path);
        Process.Start(info);
    }
}
