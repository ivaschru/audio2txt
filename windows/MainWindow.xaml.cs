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
    private ReadingParagraph? sounding;
    private bool isPlaying;
    private bool changingPlayer;
    private bool rendering;
    private bool exiting;
    private bool updatingCloud;
    private DateTimeOffset? syncEditsAfter;
    private DateTimeOffset nextMaintenance;
    private readonly AutoSyncSchedule syncSchedule = new();
    private readonly CloudJobs jobs;
    private Recording? Item => Recordings.SelectedItem as Recording;
    private Transcript? Text => Item?.Working;
    private bool Edited => Item?.Manual == true;

    internal MainWindow(Library library)
    {
        this.library = library;
        scrub = new(player.Pause, SeekTo, PlayWhenReady);
        localJobs = new LocalJobs(busy, () => Refresh(true));
        engine = new LocalEngine(library.EngineDirectory);
        cloud = new Cloud(library.Root);
        jobs = new CloudJobs(library, busy, item =>
        {
            // Проценты остальных записей обновляются через привязку строки.
            // Их ответы не меняют кнопки и выбранную версию текущего текста.
            if (Item == item) Refresh(true);
        });
        account = cloud.Restore();
        library.SwitchAccount(account?.AccountId);
        InitializeComponent();
        saveTyping.Tick += (_, _) => FlushTyping();
        App.Theme(library.Preferences);
        var icon = Path.Combine(AppContext.BaseDirectory, "Resources", "Audio2TXT.ico");
        SpeakersBox.IsChecked = library.Preferences.Speakers;
        SpeakersBox.Click += (_, _) => { library.Preferences.Speakers = SpeakersBox.IsChecked == true; library.SaveSettings(); };
        StartBar.Visibility = library.Preferences.HideStart ? Visibility.Collapsed : Visibility.Visible;
        Deactivated += (_, _) => { FinishAssignment(); CloseSwipe(); };
        PreviewTouchDown += CloseOutsideSwipe;
        PreviewMouseDown += CloseOutsideSwipe;
        Activated += (_, _) => _ = RefreshBalance();
        Activated += (_, _) => UsageStatistics.Record(library.Preferences, UsageEvent.Active, library.SaveSettings);
        Activated += (_, _) => { if (library.Preferences.Theme == "Системная") App.Theme(library.Preferences); };
        SizeChanged += (_, _) => { if (Tour.IsVisible) DrawHint(); };
        CancelModelDownload.Click += (_, _) =>
        {
            CancelModelDownload.IsEnabled = false;
            localJobs.CancelAll();
            engine.CancelModelDownload();
        };
        engine.ModelDownloadChanged += active =>
        {
            CancelModelDownload.Visibility = active ? Visibility.Visible : Visibility.Collapsed;
            CancelModelDownload.IsEnabled = active;
            if (!active) JobProgress.Visibility = Visibility.Collapsed;
        };
        engine.Changed += progress =>
        {
            JobProgress.Visibility = progress.Percent >= 100 ? Visibility.Collapsed : Visibility.Visible;
            JobProgress.Value = progress.Percent;
            Status(progress.Display);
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
        online.Tick += async (_, _) =>
        {
            if (TryInstallUpdate()) return;
            await CloudTick();
        };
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
        if (!localJobs.WhenIdle.IsCompleted)
        {
            localJobs.CancelAll();
            await localJobs.WhenIdle;
        }
        if (busy.Count > 0 || updatingCloud || preparing || importing) { Status("Дождитесь сохранения текущей операции."); return; }
        if (!FlushTyping()) return;
        DetachDesktop();
        Application.Current.Shutdown();
    }

    private void DetachDesktop()
    {
        exiting = true;
        DropUpdate();
        timer.Stop();
        online.Stop();
        meetings.Dispose();
        dictation.Dispose();
        login?.Cancel();
        StopPlayer();
        tray.Dispose();
        showRequest.Unregister(null);
        wake.Dispose();
    }

    private Recording? lastRemoved;

    private void Status(string text)
    {
        StatusText.Text = text;
        // «Отменить» относится только к последнему сообщению о переносе.
        // Чужая запись после смены аккаунта не должна остаться доступной.
        lastRemoved = null;
        UndoTrash.Visibility = Visibility.Collapsed;
    }

    private void ShowSync(bool running)
    {
        SyncButton.IsEnabled = !running;
        SyncRing.Visibility = running ? Visibility.Visible : Visibility.Collapsed;
        SyncIdle.Visibility = running ? Visibility.Collapsed : Visibility.Visible;
        AutomationProperties.SetName(SyncButton, running ? "Идёт синхронизация" : "Синхронизировать");
    }

    private void Refresh(bool preserveExpansion = false)
    {
        if (rendering) return;
        rendering = true;
        try
        {
            var item = Item;
            AccountButton.Content = account?.Email ?? "Войти в Audio2TXT";
            CabinetButton.Visibility = account != null && item?.ServerId != null ? Visibility.Visible : Visibility.Collapsed;
            BuyButton.Visibility = account != null && item?.MissingKopecks != null ? Visibility.Visible : Visibility.Collapsed;
            AccountButton.ToolTip = account?.Email;
            SyncButton.Visibility = account == null ? Visibility.Collapsed : Visibility.Visible;
            ShowSync(updatingCloud);
            if (lastRemoved != null && (!lastRemoved.Removed || !CanUse(lastRemoved) || !library.Items.Contains(lastRemoved)))
            {
                lastRemoved = null;
                UndoTrash.Visibility = Visibility.Collapsed;
            }
            Detail.Visibility = item is null ? Visibility.Collapsed : Visibility.Visible;
            Empty.Visibility = item is null ? Visibility.Visible : Visibility.Collapsed;
            if (item is null) { StopEditing(); return; }
            var audio = library.Audio(item) is not null;
            var working = busy.Contains(item.Id);
            TitleText.Text = item.Title;
            TitleText.ToolTip = item.CloudHint;
            CardActivity.Visibility = item.IsRecognizing ? Visibility.Visible : Visibility.Collapsed;
            bool download = !audio && account != null && item.ServerId != null && item.CloudAudio;
            DownloadButton.Visibility = download ? Visibility.Visible : Visibility.Collapsed;
            DownloadButton.IsEnabled = !working;
            SourceText.Text = item.SourceLabel is { Length: > 0 } source ? "Источник — " + source : "";
            if (!audio && !download && !item.HasTranscript && item.ServerId != null)
                SourceText.Text = SourceText.Text.Length == 0 ? "Аудио на исходном устройстве" :
                    SourceText.Text + " · Аудио на исходном устройстве";
            SourceText.Visibility = SourceText.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            Player.Visibility = audio ? Visibility.Visible : Visibility.Collapsed;
            if (audio && playing is null && !scrub.Dragging)
            {
                // У импортированного файла длительность бывает неизвестна
                // до MediaOpened. Открытие без Play оставляет запись на паузе.
                if (item.Duration <= 0) OpenPlayer();
                else SetTimeline(TimeSpan.Zero, TimeSpan.FromMilliseconds(item.Duration));
            }
            LocalButton.Content = localJobs.Waiting(item) ? "Убрать из очереди" :
                localJobs.Contains(item) ? "Отменить" : "На этом ПК";
            LocalButton.IsEnabled = localJobs.Contains(item) || audio && !working && !item.CloudProcessing;
            ProcessingCard.Visibility = audio || item.JobId != null ? Visibility.Visible : Visibility.Collapsed;
            CloudButton.Content = item.JobId == null || item.ReadyToStart ? "В облаке" : "Обновить статус";
            CloudButton.IsEnabled = (audio || item.JobId != null) && !working;
            RecognizePanel.Header = item.HasTranscript ? "Расшифровать заново" : "Расшифровать";
            if (!preserveExpansion) RecognizePanel.IsExpanded = !item.HasTranscript || item.IsRecognizing;
            TextControls.Visibility = item.HasTranscript ? Visibility.Visible : Visibility.Collapsed;
            Versions.Visibility = HasAlternatives(item) ? Visibility.Visible : Visibility.Collapsed;
            Versions.Content = item.History.Conflict ? "Разобрать конфликт" : item.History.Preview != null ? "Новый вариант" : "Сравнить";
            EditButton.IsEnabled = item.Working?.Cues.Count > 0;
            UploadText.Visibility = item.Local is null || item.ServerId != null || item.AccountScope != null ? Visibility.Collapsed : Visibility.Visible;
            UploadText.IsEnabled = !working && CanUse(item) && item.Working?.Empty < 0 && !item.History.Conflict;
            UpdateText();
            if (Recordings.Items.Count > 0) Recordings.Items.Refresh();
        }
        finally { rendering = false; }
    }

    private bool CanUse(Recording item) => item.VisibleFor(account?.AccountId);

    private void AccountChanged()
    {
        balance = null;
        syncEditsAfter = null;
        _ = RefreshBalance();
        StopPlayer();
        library.SwitchAccount(account?.AccountId);
        App.Theme(library.Preferences);
        SpeakersBox.IsChecked = library.Preferences.Speakers;
        _ = CheckAutoSync();
        visible.Refresh();
        if (Item == null && Recordings.Items.Count > 0) Recordings.SelectedIndex = 0;
        StopEditing();
        UpdateText();
    }

    private void Maintenance()
    {
        if (!checking) UpdatePackage.RemoveUnused(UpdateDirectory, stagedUpdate?.PathOnDisk);
        try { library.ExpireAudio(row => busy.Contains(row.Id) || playing == row); }
        catch (Exception ex) { Status("Не удалось очистить папку записи. " + ex.Message); }
    }
    private void Selected(object sender, SelectionChangedEventArgs e)
    {
        if (rendering) return;
        StopPlayer();
        StopEditing();
        Refresh();
    }

    private void UpdateText()
    {
        var document = Text;
        if (ReferenceEquals(displayedDocument, document)) return;
        // Подтверждение собственной правки не должно закрывать редактор.
        if (editing == Item && editing != null && document != null && Edited && document.Matches(displayedDocument))
        {
            displayedDocument = document;
            return;
        }
        if (editing != null) StopEditing();
        displayedDocument = document;
        TranscriptRows.ItemsSource = document is null ? null : ReadingParagraph.From(document, Edited).ToArray();
        if (SearchRow.Visibility == Visibility.Visible) FilterRows();
        HighlightPlayback(player.Position);
    }

    private void HighlightPlayback(TimeSpan position)
    {
        // Пока открывается файл или ползунок захвачен, звук приостановлен.
        // Не меняем SelectedItem и фокус при смене звучащей реплики.
        var next = isPlaying && !scrub.Dragging && !scrub.Pending.HasValue &&
                   TranscriptRows.ItemsSource is ReadingParagraph[] rows
            ? ReadingParagraph.PlayingAt(rows, position.TotalMilliseconds) : null;
        if (ReferenceEquals(sounding, next)) return;
        sounding?.SetPlaying(false);
        sounding = next;
        sounding?.SetPlaying(true);
    }

    private async Task Work(Recording item, Func<Task> work)
    {
        if (!busy.Add(item.Id)) return;
        Refresh(true);
        try { await work(); }
        catch (Exception ex) { Status(ex.Message); }
        finally { busy.Remove(item.Id); Refresh(true); }
    }

    private void AddClick(object sender, RoutedEventArgs e)
    {
        // Панель можно скрыть также во время сведения. Повторное нажатие
        // возвращает прогресс сохранения, повторно остановить запись нельзя.
        var action = capture is null ? "Начать запись" :
            capturing is null ? "Показать сохранение" : "Остановить запись";
        Menu((Button)sender, ("Добавить из файла", () => _ = Import()),
            (action, () => { if (capture != null && capturing == null) ShowCapture(); else _ = ToggleRecord(); }));
    }

    private bool importing;
    private async Task Import()
    {
        if (importing) return;
        importing = true;
        try
        {
            var dialog = new OpenFileDialog
            {
                Multiselect = true,
                Filter = "Аудио и видео|*.wav;*.mp3;*.m4a;*.aac;*.flac;*.ogg;*.opus;*.webm;*.mp4;*.mov;*.mkv;*.caf;*.aiff|Все файлы|*.*"
            };
            if (dialog.ShowDialog(this) != true) return;
            foreach (var path in dialog.FileNames) Recordings.SelectedItem = await library.ImportAsync(path);
            if (Item != null) Recordings.ScrollIntoView(Item);
            Status("Добавлено файлов в библиотеку – " + dialog.FileNames.Length);
        }
        catch (Exception error) { Status(error.Message); }
        finally { importing = false; }
    }

    private async void EmptyRecordClick(object sender, RoutedEventArgs e) => await ToggleRecord();

    private async Task ToggleRecord()
    {
        if (capture is { } current && capturing is { } item)
        {
            capturing = null;
            EmptyRecord.IsEnabled = false;
            trayRecord.Enabled = false;
            trayRecord.Text = "Сохранение записи…";
            // Один источник времени и один прогресс для двух окон. Если
            // панель скрыта, остановка из библиотеки не открывает её снова.
            void Saving(int percent)
            {
                // Progress<T> доставляет сообщения через очередь диспетчера.
                // Последний процент может прийти после закрытия этой записи.
                if (capture != current) return;
                var elapsed = current.Elapsed.ToString(@"hh\:mm\:ss");
                ShowCaptureBar(elapsed, percent);
                captureWindow?.Saving(elapsed, percent);
            }
            try
            {
                var stopping = current.StopAsync(new Progress<int>(Saving));
                Saving(0);
                var recording = await stopping;
                item.AudioName = Path.GetFileName(recording);
                item.Duration = (int)Math.Min(int.MaxValue, current.Elapsed.TotalMilliseconds);
                library.Add(item);
                ShowLibrary();
                Recordings.SelectedItem = item;
                Recordings.ScrollIntoView(item);
                Status(current.Failure is null ? "Запись сохранена." : "Запись сохранена до сбоя аудиоустройства.");
            }
            catch (Exception error) { Status(error.Message + " Папка записи: " + library.Folder(item)); }
            finally
            {
                captureWindow?.ForceClose();
                captureWindow = null;
                capture = null;
                CaptureBar.Visibility = Visibility.Collapsed;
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
        var created = new Recording { Created = now, LocalOwner = account?.AccountId, Title = $"Запись на Windows · {now:dd.MM.yyyy HH:mm}" };
        capture = new AudioCapture(library.Folder(created), systemAudio: true);
        try { await capture.StartAsync(); }
        catch (Exception ex) { capture = null; Status("Не удалось открыть аудиовход или выход. " + ex.Message); ShowLibrary(); SetupRecording(); return; }
        capturing = created;
        EmptyRecord.Content = "Остановить запись";
        trayStatus.Visible = true;
        captureWindow = new CaptureWindow(capture, () => _ = ToggleRecord(), library.Preferences, library.SaveSettings);
        captureWindow.IsVisibleChanged += (_, e) => CaptureVisibility((bool)e.NewValue);
        var elapsed = capture.Elapsed.ToString(@"hh\:mm\:ss");
        ShowCaptureBar(elapsed);
        captureWindow.UpdateLevels(elapsed);
        ShowCapture();
    }

    private void ShowCapture() => captureWindow?.ShowPanel();

    private void ShowCaptureBar(string elapsed, int? percent = null)
    {
        CaptureState.Text = percent is null ? "Идёт запись" : $"Сохранение · {percent}%";
        CaptureTime.Text = elapsed;
        CaptureStop.Visibility = percent is null ? Visibility.Visible : Visibility.Collapsed;
        CaptureBar.Visibility = Visibility.Visible;
    }

    // Событие видимости учитывает также закрытие через Alt+F4 и возврат из трея.
    private void CaptureVisibility(bool shown) =>
        CaptureToggle.Content = shown ? "Скрыть панель" : "Показать панель";

    private void ToggleCaptureClick(object sender, RoutedEventArgs e)
    {
        if (captureWindow is { IsVisible: true }) captureWindow.Hide();
        else ShowCapture();
    }

    private async void StopCaptureClick(object sender, RoutedEventArgs e)
    {
        if (capturing is not null) await ToggleRecord();
    }

    private void Tick()
    {
        if (capture is { } active && capturing is not null)
        {
            active.CheckDevices();
            var label = active.Elapsed.ToString(@"hh\:mm\:ss");
            trayRecord.Text = $"Остановить запись ({label})";
            tray.Text = $"Audio2TXT · запись {label}";
            CaptureTime.Text = label;
            captureWindow?.UpdateLevels(label);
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
        HighlightPlayback(position);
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
        HighlightPlayback(player.Position);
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

    private void SeekStarted(object sender, DragStartedEventArgs e)
    {
        scrub.Begin(isPlaying);
        HighlightPlayback(player.Position);
    }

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
        HighlightPlayback(position);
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
            HighlightPlayback(TimeSpan.FromMilliseconds(cue.Start));
        }
    }

    private readonly LocalJobs localJobs;

    private async void LocalClick(object sender, RoutedEventArgs e)
    {
        if (Item is not { } item) return;
        if (localJobs.Contains(item)) { localJobs.Cancel(item); return; }
        if (library.Audio(item) is not { } audio) return;
        var speakers = SpeakersBox.IsChecked == true;
        var dictionary = new TranscriptionDictionary(library.Preferences);
        await localJobs.Add(item, async token =>
        {
            bool finished = false;
            var progress = new Progress<EngineProgress>(p =>
            {
                if (finished || token.IsCancellationRequested) return;
                item.LocalStatus = p.Display;
                JobProgress.Value = p.Percent;
                JobProgress.Visibility = Visibility.Visible;
                Status(p.Display);
            });
            try
            {
                var document = await engine.RecognizeAsync(audio, speakers, dictionary, library.Preferences,
                    item.Duration, progress, token);
                token.ThrowIfCancellationRequested();
                item.Offer(document);
                item.Duration = document.DurationMs > 0 ? document.DurationMs :
                    Math.Max(item.Duration, document.Cues.Select(x => x.End).DefaultIfEmpty().Max());
                item.Transcribed = DateTimeOffset.Now;
                library.Save();
                library.SaveSettings();
                UsageStatistics.Record(library.Preferences, UsageEvent.TranscriptOk);
                if (Item == item)
                {
                    RecognizePanel.IsExpanded = false;
                    Recordings.ScrollIntoView(item);
                }
                Status(item.History.Preview == null ? "Расшифровка сохранена." : "Новый вариант готов для сравнения.");
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested)
            {
                Status("Расшифровка отменена.");
                throw;
            }
            catch (Exception ex)
            {
                Status(ex.Message);
                UsageStatistics.Record(library.Preferences, UsageEvent.TranscriptError);
                throw;
            }
            finally { finished = true; JobProgress.Visibility = Visibility.Collapsed; }
        });
    }

    private void RenameClick(object sender, RoutedEventArgs e)
    {
        if (Item is { } item) Rename(item);
    }

    private void Rename(Recording item)
    {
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
        item.Rename(field.Text.Trim());
        library.Save();
        Refresh(true);
    }

    private void AccountClick(object sender, RoutedEventArgs e)
    {
        if (account is not { } current) { _ = SignIn(); return; }
        Menu(AccountButton, ("Баланс · " + (balance?.Display ?? "обновить"), () => _ = RefreshBalance(true)),
            ("Пополнить баланс", () => Cloud.Open(cloud.BuyMinutes)),
            ("Перейти в кабинет", () => Cloud.Open(cloud.Cabinet)),
            ("Выйти", () => _ = SignOut(current)));
    }

    private CloudBalance? balance;
    private int balanceRequest;
    private async Task RefreshBalance(bool manual = false)
    {
        if (account is not { } current) return;
        var request = ++balanceRequest;
        try
        {
            var result = await cloud.BalanceAsync(current);
            if (request != balanceRequest || account != current) return;
            balance = result;
            if (balance.AvailableKopecks is long available)
            {
                foreach (var row in library.Items.Where(row => CanUse(row) && row.MissingKopecks != null &&
                             row.RequiredKopecks <= available))
                {
                    // Пополнение снимает сообщение, повтор требует клика.
                    row.MissingKopecks = null;
                    row.CloudStatus = "Можно запустить в облаке";
                    if (row == Item) BuyButton.Visibility = Visibility.Collapsed;
                }
            }
            if (manual) Status("Баланс · " + result.Display);
        }
        catch (Exception ex) { if (manual && account == current) Status(ex.Message); }
    }

    private void BuyClick(object sender, RoutedEventArgs e) => Cloud.Open(cloud.BuyMinutes);
    private void CabinetClick(object sender, RoutedEventArgs e)
    {
        if (Item is { ServerId: { } id } row) Cloud.Open(row.HasServerText ? cloud.Editor(id) : cloud.Cabinet);
    }

    private async Task SignIn()
    {
        login?.Cancel();
        var attempt = new CancellationTokenSource();
        login = attempt;
        Status("Завершите вход в браузере.");
        try
        {
            var previous = account;
            // Проверяем занятость при возврате из браузера. Записи прежнего
            // кабинета могут обновляться, пока пользователь выбирает почту.
            account = await cloud.LoginAsync(attempt.Token, () => !updatingCloud && busy.Count == 0);
            AccountChanged();
            Status("Вход выполнен.");
            if (previous != null && previous.AccessToken != account.AccessToken)
            {
                try { await cloud.RevokeAsync(previous); }
                catch (Exception) { Status("Вход выполнен. Не удалось закрыть прежний сеанс на сервере."); }
            }
        }
        catch (OperationCanceledException) { if (login == attempt) Status("Вход не завершён."); }
        catch (Exception error) { Status(error.Message); }
        finally { if (login == attempt) login = null; attempt.Dispose(); Refresh(true); }
    }

    private async Task SignOut(CloudAccount current)
    {
        if (MessageBox.Show(this, $"Выйти из аккаунта {current.Email}? Аудио и расшифровки останутся на этом ПК и будут доступны после следующего входа.",
            "Audio2TXT", MessageBoxButton.YesNo) != MessageBoxResult.Yes) return;
        if (updatingCloud || busy.Count > 0) { Status("Дождитесь завершения текущей операции."); return; }
        login?.Cancel();
        try { await cloud.LogoutAsync(current); account = null; AccountChanged(); Status("Вышли из аккаунта."); }
        catch (Exception error) { Status(error.Message); }
        Refresh(true);
    }

    private async void CloudClick(object sender, RoutedEventArgs e)
    {
        if (account is not { } current) { await SignIn(); return; }
        if (Item is not { } item || !CanUse(item)) return;
        if (item.JobId != null) { await PollJob(item, current, item.ReadyToStart); return; }
        if (library.Audio(item) is not { } audio) return;
        var speakers = SpeakersBox.IsChecked == true;
        await jobs.UploadAsync(item, async () =>
        {
            if (item.ServerId == null && item.Local == null && item.AccountScope == null && !item.CloudDeleted)
            {
                try { await library.SaveCardAsync(cloud, item, current); }
                catch (CloudHttpException ex) when ((int)ex.Status == 404) { /* прежний API без карточек */ }
            }
            return await CloudAudio.UploadAsync(audio, wave =>
            {
                item.CloudStatus = "Извлекаем звуковую дорожку…";
                return engine.ExtractAudioAsync(audio, wave);
            }, path =>
            {
                item.CloudStatus = "Загрузка записи…";
                return cloud.UploadAsync(path, item, speakers, current, x => item.CloudStatus = $"Загрузка записи {x:P0}");
            });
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
        var sent = item.Working;
        var entry = await cloud.SaveAsync(item, current);
        if (!ReferenceEquals(sent, item.Working))
            item.Pending = (item.Pending ?? new()) with { Document = item.Working, Manual = item.Manual };
        item.AcceptMetadata(entry);
        library.Save();
        library.Accept(item, await cloud.DocumentAsync(entry.Id, current));
    }

    private bool AutoSyncVisible => LibraryView.IsVisible && WindowState != WindowState.Minimized &&
        account is { } current && library.Preferences.AutoSyncAccounts.Contains(current.AccountId);

    private Task CheckAutoSync() =>
        syncSchedule.TryStart(DateTimeOffset.UtcNow, AutoSyncVisible, updatingCloud)
            ? Sync(automatic: true) : Task.CompletedTask;

    private async void SyncClick(object sender, RoutedEventArgs e) => await Sync();

    private async Task Sync(bool automatic = false)
    {
        if (updatingCloud || account is not { } current) return;
        bool Active() => account == current && (!automatic || AutoSyncVisible);
        updatingCloud = true;
        ShowSync(true);
        syncEditsAfter = null;
        if (!automatic) { Status("Синхронизация…"); _ = RefreshBalance(); }

        var issues = new List<string>();
        bool conflictNotice = false;
        // Отсутствие одного маршрута на старом сервере не должно помешать
        // остальным операциям. Ручной запуск сообщает о частичном результате.
        async Task Attempt(string area, Func<Task> operation)
        {
            if (!Active()) return;
            try { await operation(); }
            catch (Exception ex) { issues.Add(area + " — " + ex.Message); }
        }
        try
        {
            if (!automatic)
                await Task.WhenAll(library.Items.Where(x => x.JobId != null && x.ReadyToStart && CanUse(x)).ToArray()
                    .Select(x => PollJob(x, current)));
            await Attempt("Словарь", () => library.SyncDictionaryAsync(cloud, current, Active));
            await Attempt("Настройки", async () =>
            {
                var before = PreferenceRevision.From(library.Preferences);
                if (await library.SyncPreferencesAsync(cloud, current, Active))
                {
                    conflictNotice = true;
                    issues.Add("Настройки изменили на двух устройствах. При совпадении полей оставлены значения из кабинета.");
                }
                if (before == PreferenceRevision.From(library.Preferences)) return;
                App.Theme(library.Preferences);
                SpeakersBox.IsChecked = library.Preferences.Speakers;
            });
            // Сначала отправляем сохранённые на ПК изменения. При конфликте
            // сохраняем отдельный вариант на ПК, затем принимаем снимок кабинета.
            await Attempt("Отправка записей", async () =>
            {
                int conflicts = await library.PushChangesAsync(cloud, current, Active, busy);
                if (conflicts > 0)
                {
                    conflictNotice = true;
                    issues.Add($"Есть правки на двух устройствах. Сохранено на ПК без замены в кабинете — {conflicts}.");
                }
            });
            await Attempt("Получение записей", async () =>
            {
                if (!await library.PullAsync(cloud, current, Active, busy))
                    issues.Add("Часть записей занята. Повторите синхронизацию.");
                else await library.PushCardsAsync(cloud, current, Active, busy);
            });
            if (playing?.Removed == true) StopPlayer();
            visible.Refresh();
            if (Item == null && Recordings.Items.Count > 0) Recordings.SelectedIndex = 0;
            SyncButton.ToolTip = issues.Count == 0 ? "Обновить записи, словарь и настройки без передачи аудио" :
                string.Join(Environment.NewLine, issues);
            SyncLabel.Text = issues.Count == 0 ? "Синхронизировать" : "Синхронизировать · !";
            if (issues.Count > 0 && (!automatic || conflictNotice)) Status(string.Join(" ", issues));
            else if (!automatic) Status("Синхронизация завершена.");
        }
        finally
        {
            updatingCloud = false;
            Refresh(true);
        }
    }

    private async Task CloudTick()
    {
        if (DateTimeOffset.Now >= nextMaintenance)
        {
            nextMaintenance = DateTimeOffset.Now.AddMinutes(1);
            Maintenance();
            _ = CheckVersion(false);
            Refresh(true);
        }
        if (updatingCloud || account is not { } current) return;
        // Каждая запись опрашивается независимо. Даже если сервер медленно
        // отдаёт один документ, следующий тик подхватит новые задания.
        // Снимок списка нужен из-за возможного обновления библиотеки во время await.
        var pending = library.Items.Where(x => (!x.Removed || x.Pending?.TrashChanged == true) &&
            x.JobId != null && !x.ReadyToStart && CanUse(x)).ToArray();
        await Task.WhenAll(pending.Select(item => PollJob(item, current)));
        if (syncEditsAfter <= DateTimeOffset.UtcNow && AutoSyncVisible && !typing)
        {
            syncEditsAfter = null;
            await Sync(automatic: true);
        }
        else await CheckAutoSync();
    }

    private Task PollJob(Recording item, CloudAccount current, bool resume = false) =>
        jobs.PollAsync(item, id => cloud.JobAsync(id, current), id => cloud.DocumentAsync(id, current),
            async (id, dictionary) =>
            {
                try { await cloud.StartAsync(id, current, dictionary); }
                finally { _ = RefreshBalance(); }
            }, resume, (card, id, preview) => cloud.LinkAsync(card, id, preview, current));

    private void DetailMenu(object sender, RoutedEventArgs e) { if (Item is { } item) Menu((Button)sender, Actions(item)); }
    private void RecordingMenu(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource is DependencyObject source &&
            ItemsControl.ContainerFromElement(Recordings, source) is ListBoxItem row &&
            row.DataContext is Recording item)
        {
            Menu(row, Actions(item));
            e.Handled = true;
        }
    }
    private (string, Action)[] Actions(Recording item)
    {
        var actions = new List<(string, Action)> { ("Переименовать", () => Rename(item)) };
        if (library.Audio(item) is { } path) actions.Add(("Показать аудио в Проводнике", () => Explore(path, select: true)));
        if (account != null && item.ServerId is { } id && CanUse(item))
        {
            actions.Add(("Открыть в кабинете", () => Cloud.Open(item.HasServerText ? cloud.Editor(id) : cloud.Cabinet)));
            if (account is not null && !busy.Contains(item.Id))
            {
                if (item.CloudAudio && library.Audio(item) is null) actions.Add(("Скачать аудио", () => _ = Download(item)));
            }
        }
        if (!busy.Contains(item.Id)) actions.Add(("В корзину", () => RemoveLocal(item)));
        return actions.ToArray();
    }

    private async void DownloadClick(object sender, RoutedEventArgs e)
    {
        if (Item is { } item) await Download(item);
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
        try { library.SetRemoved(item, true); }
        catch (Exception ex) { Status(ex.Message); return; }
        visible.Refresh();
        if (Item is null && Recordings.Items.Count > 0) Recordings.SelectedIndex = 0;
        Status("Запись перемещена в «Недавно удалённые».");
        lastRemoved = item;
        UndoTrash.Visibility = Visibility.Visible;
        if (AutoSyncVisible) _ = Sync(automatic: true);
        Refresh();
    }

    private void UndoTrashClick(object sender, RoutedEventArgs e)
    {
        if (lastRemoved is { Removed: true } item && CanUse(item)) RestoreRecording(item);
    }

    private void RestoreRecording(Recording item)
    {
        // Один путь для быстрой отмены и корзины. Если сервер уже принял
        // перенос или ответ ещё в пути, восстановление уйдёт следующим PATCH.
        try { library.SetRemoved(item, false); }
        catch (Exception ex) { Status(ex.Message); return; }
        visible.Refresh();
        Recordings.SelectedItem = item;
        Recordings.ScrollIntoView(item);
        Status("Запись восстановлена.");
        if (AutoSyncVisible) _ = Sync(automatic: true);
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
        var purge = new Button { Content = "Удалить навсегда с ПК" };
        // Для общей корзины оставляем серверу очистку по истечении срока.
        // Локальный файл может понадобиться после восстановления на телефоне.
        void UpdatePurge() => purge.Visibility = list.SelectedItem is Recording { SharedTrash: false }
            ? Visibility.Visible : Visibility.Collapsed;
        list.SelectionChanged += (_, _) => UpdatePurge();
        UpdatePurge();
        panel.Children.Add(new WrapPanel { Children = { restore, purge }, Margin = new Thickness(0, 10, 0, 0) });
        restore.Click += (_, _) =>
        {
            if (list.SelectedItem is not Recording item) return;
            RestoreRecording(item);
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
                    FileName = TranscriptExport.FileName(item.Title, ext) };
                if (save.ShowDialog(this) == true)
                    TranscriptExport.Save(save.FileName, text, item.Title, settings.ExportNames, settings.ExportTimes, edited);
            });
        menu.Items.Add(new Separator());
        Add("Копировать в буфер обмена", () => { Clipboard.SetText(Plain()); Status("Текст скопирован."); });
        Add("Копировать TXT-файл", () =>
        {
            var file = TranscriptFileData(library.SaveText(item, Plain()));
            Clipboard.SetDataObject(file, copy: true);
            Status("TXT-файл скопирован.");
        });
        menu.IsOpen = true;
    }

    // FileDrop позволяет Проводнику и мессенджерам принять TXT как вложение.
    // Собираем объект отдельно, чтобы проверять его без изменения буфера пользователя.
    internal static DataObject TranscriptFileData(string path)
    {
        var data = new DataObject();
        data.SetFileDropList(new System.Collections.Specialized.StringCollection { path });
        return data;
    }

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
