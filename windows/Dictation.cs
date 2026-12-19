using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading.Channels;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;
using NAudio.Wave;

namespace Audio2TXT;

internal sealed class Dictation : IDisposable
{
    private readonly Settings settings;
    private readonly LocalEngine engine;
    private readonly Action<string> status;
    private readonly Func<bool> recording;
    private readonly DictationBadge badge;
    private readonly HwndSource hotkeyWindow = new(new HwndSourceParameters("Audio2TXT.Dictation")
        { Width = 0, Height = 0, WindowStyle = 0 });
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(75) };
    private WaveInEvent? capture;
    private DictationSignal? signal;
    private Process? worker;
    private Task recognition = Task.CompletedTask;
    private Task posting = Task.CompletedTask;
    private DictationDelivery delivery = new();
    private DateTimeOffset unloadAt = DateTimeOffset.MaxValue;
    private int key;
    private ModifierKeys modifiers;
    private bool hotkeyRegistered, stopping, live, disposed;
    private string? last;
    private string? failure;
    public bool Busy => capture is not null || stopping;
    public bool CanCopy => !Busy && !string.IsNullOrEmpty(last);
    public bool Registered => hotkeyRegistered;

    internal Dictation(Settings settings, LocalEngine engine, Action<string> status, Func<bool> recording,
        Action? saveSettings = null)
    {
        this.settings = settings;
        this.engine = engine;
        this.status = status;
        this.recording = recording;
        badge = new DictationBadge(settings, saveSettings ?? (() => { }));
        hotkeyWindow.AddHook(Receive);
        timer.Tick += (_, _) => Tick();
        timer.Start();
        Apply();
    }

    // RegisterHotKey reserves just the chosen chord. A low-level hook that
    // observed normal typing in all other applications isn't needed.
    internal void SuspendShortcut()
    {
        if (hotkeyRegistered) UnregisterHotKey(hotkeyWindow.Handle, 1);
        hotkeyRegistered = false;
    }

    internal void Apply()
    {
        SuspendShortcut();
        if (!settings.Dictation)
        {
            if (Busy) _ = StopAsync();
            else CloseWorker();
            return;
        }
        var shortcut = new KeyGestureConverter().ConvertFromInvariantString(settings.DictationKey) as KeyGesture;
        if (shortcut is null) return;
        key = KeyInterop.VirtualKeyFromKey(shortcut.Key);
        modifiers = shortcut.Modifiers;
        // The WPF ModifierKeys bit layout matches MOD_ALT/CONTROL/SHIFT/WIN.
        // MOD_NOREPEAT prevents auto-repeat from toggling a session off.
        hotkeyRegistered = RegisterHotKey(hotkeyWindow.Handle, 1, (uint)modifiers | 0x4000, (uint)key);
        if (!hotkeyRegistered) status("Эту клавишу уже использует система или другое приложение.");
        if (!Busy && worker is not null) ScheduleUnload();
    }

    private IntPtr Receive(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (message != 0x0312 || !hotkeyRegistered) return IntPtr.Zero;
        handled = true;
        if (!stopping)
        {
            if (capture is null) Start();
            else if (!settings.HoldToDictate) _ = StopAsync();
        }
        return IntPtr.Zero;
    }

    private void Start()
    {
        if (recording()) { Feedback("Диктовка доступна после остановки записи."); return; }
        if (!engine.DictationReady) { _ = PrepareAsync(); return; }
        try
        {
            // WAVE_MAPPER selects the default microphone and performs a
            // continuous format conversion to mono. Resampling each phrase
            // after cutting loses the phase and the context at its edges.
            var source = new WaveInEvent
            {
                DeviceNumber = -1, WaveFormat = new WaveFormat(DictationChunker.Rate, 16, 1),
                BufferMilliseconds = 20, NumberOfBuffers = 4
            };
            live = settings.InsertAsYouGo;
            delivery = new();
            failure = null;
            var chunks = Channel.CreateUnbounded<DictationChunk>(
                new UnboundedChannelOptions { SingleWriter = true, SingleReader = true });
            var chunker = new DictationChunker(live);
            signal = chunker.Signal;
            source.DataAvailable += (_, e) =>
            {
                // NAudio reuses e.Buffer immediately. All retained samples
                // are copied into the chunker; no microphone file is created.
                var pcm = MemoryMarshal.Cast<byte, short>(e.Buffer.AsSpan(0, e.BytesRecorded));
                var samples = new float[pcm.Length];
                for (int i = 0; i < samples.Length; i++) samples[i] = pcm[i] / 32768f;
                if (chunker.Append(samples) is { } chunk) chunks.Writer.TryWrite(chunk);
            };
            source.RecordingStopped += (_, e) =>
            {
                // RecordingStopped follows the last DataAvailable even when
                // an audio endpoint vanishes. The channel guarantees order
                // between previews and the final overlap-only flush.
                if (chunker.Finish() is { } final) chunks.Writer.TryWrite(final);
                chunks.Writer.TryComplete(e.Exception);
                hotkeyWindow.Dispatcher.InvokeAsync(() =>
                {
                    if (!disposed && capture == source && !stopping) _ = StopAsync(alreadyStopped: true);
                });
            };
            capture = source;
            unloadAt = DateTimeOffset.MaxValue;
            source.StartRecording();
            recognition = DecodeAsync(chunks.Reader);
            badge.UpdateSignal(signal);
            badge.Display("Идёт диктовка", listening: true);
            status("Идёт диктовка");
        }
        catch (Exception ex)
        {
            capture?.Dispose();
            capture = null;
            ScheduleUnload();
            Feedback("Микрофон недоступен. " + ex.Message);
        }
    }

    private async Task PrepareAsync()
    {
        stopping = true;
        try
        {
            badge.Display("Подготовка диктовки…");
            await engine.EnsureDictationAsync();
            Feedback("Диктовка готова. Нажмите горячую клавишу ещё раз.");
        }
        catch (Exception ex) { Feedback(ex.Message); }
        finally { stopping = false; }
    }

    private static bool Down(int code) => GetAsyncKeyState(code) < 0;
    private bool Held() => Down(key) &&
        (!modifiers.HasFlag(ModifierKeys.Control) || Down(0x11)) &&
        (!modifiers.HasFlag(ModifierKeys.Alt) || Down(0x12)) &&
        (!modifiers.HasFlag(ModifierKeys.Shift) || Down(0x10)) &&
        (!modifiers.HasFlag(ModifierKeys.Windows) || Down(0x5B) || Down(0x5C));

    private void Tick()
    {
        if (!Busy && DateTimeOffset.Now >= unloadAt) { CloseWorker(); return; }
        if (stopping || capture is null) return;
        if (settings.HoldToDictate && !Held()) { _ = StopAsync(); return; }
        if (signal != null) badge.UpdateSignal(signal);
        // During streaming the next edit box may gain focus in the middle
        // of a pause. Never post already accepted characters a second time.
        if (live && delivery.Pending.Length > 0 && posting.IsCompleted)
            posting = DeliverAsync();
    }

    private async Task DecodeAsync(ChannelReader<DictationChunk> chunks)
    {
        try
        {
            // Capture the settings before the first await. An edit during
            // live insertion is picked up by the next dictation.
            var configuration = JsonSerializer.Serialize(new
            {
                start = new { hints = settings.ActiveDictionary.Hints, spelling = new TranscriptionDictionary(settings).EffectiveSpelling }
            });
            // Warm up on key-down while speech is still arriving. This
            // single reader is the only owner of the worker's two pipes.
            if (worker is null || worker.HasExited)
            {
                CloseWorker();
                worker = engine.CreateDictationWorker();
                using var ready = await ReplyAsync(worker);
                if (!ready.RootElement.TryGetProperty("ready", out var value) || !value.GetBoolean())
                    throw new InvalidOperationException("Не удалось запустить модель диктовки.");
            }
            await worker.StandardInput.WriteLineAsync(configuration);
            await worker.StandardInput.FlushAsync();
            using (var started = await ReplyAsync(worker))
                if (!started.RootElement.TryGetProperty("ready", out var startedState) || !startedState.GetBoolean())
                    throw new InvalidOperationException("Не удалось запустить модель диктовки.");
            await foreach (var chunk in chunks.ReadAllAsync())
            {
                if (disposed || worker is null) return;
                var message = await Task.Run(() => JsonSerializer.Serialize(new
                {
                    pcm = Convert.ToBase64String(MemoryMarshal.AsBytes(chunk.Samples.AsSpan())),
                    leadingOverlap = chunk.LeadingOverlap,
                    trailingOverlap = chunk.TrailingOverlap
                }));
                await worker.StandardInput.WriteLineAsync(message);
                await worker.StandardInput.FlushAsync();
                using var reply = await ReplyAsync(worker);
                if (!reply.RootElement.TryGetProperty("text", out var text))
                    throw new InvalidOperationException("Не удалось распознать диктовку.");
                delivery.Append(text.GetString() ?? "");
            }
        }
        catch (Exception ex)
        {
            if (disposed) return;
            failure = ex.Message;
            // Do not carry a stitcher's incomplete phrase into a new session.
            CloseWorker();
            if (!stopping) _ = hotkeyWindow.Dispatcher.InvokeAsync(() => _ = StopAsync());
        }
    }

    private static async Task<JsonDocument> ReplyAsync(Process process)
    {
        var line = await process.StandardOutput.ReadLineAsync();
        return JsonDocument.Parse(line ?? throw new InvalidOperationException("Движок диктовки завершился."));
    }

    internal async Task StopAsync(bool alreadyStopped = false)
    {
        if (capture is null || stopping) return;
        stopping = true;
        // Диктовка бывает разбита на несколько фрагментов. Отмечаем итог
        // один раз, независимо от количества попыток вставки готового текста.
        bool recognized = false;
        signal = null;
        badge.Display("Распознаём диктовку");
        try
        {
            if (!alreadyStopped) capture.StopRecording();
            await recognition;
            if (disposed) return;
            recognized = failure is null && delivery.Full.Length > 0;
            if (delivery.Full.Length > 0) last = delivery.Full;
            await posting;
            // As on Mac, allow the focus to settle briefly after release.
            // A failed post does not consume any character of the suffix.
            long deadline = Environment.TickCount64 + 1000;
            while (delivery.Pending.Length > 0 && !disposed)
            {
                await DeliverAsync();
                if (delivery.Pending.Length == 0 || Environment.TickCount64 >= deadline) break;
                await Task.Delay(150);
            }
            if (disposed) return;
            if (delivery.Pending.Length > 0)
            {
                var message = delivery.Posted > 0 ? "Часть текста не вставилась" : "Текст не вставился";
                var remainder = delivery.Pending;
                badge.Display(message, copy: () => CopyText(remainder));
                status(message + ". Можно скопировать оставшийся текст.");
            }
            else if (failure is not null) Feedback(failure);
            else if (delivery.Full.Length == 0) Feedback("Речь не распознана.");
            else { badge.Hide(); status("Диктовка завершена"); }
        }
        catch (Exception ex) { CloseWorker(); Feedback(ex.Message); }
        finally
        {
            if (!disposed) UsageStatistics.Record(settings, recognized ? UsageEvent.DictationOk : UsageEvent.DictationError);
            capture?.Dispose();
            capture = null;
            stopping = false;
            ScheduleUnload();
        }
    }

    private void ScheduleUnload()
    {
        // Count off the retention interval only after the final response.
        // The immediate setting must never kill a worker with PCM in flight.
        if (!settings.Dictation || settings.DictationUnloadMinutes == 0) CloseWorker();
        else unloadAt = settings.DictationUnloadMinutes < 0 ? DateTimeOffset.MaxValue
            : DateTimeOffset.Now.AddMinutes(settings.DictationUnloadMinutes);
    }

    private async Task DeliverAsync()
    {
        // Ctrl/Alt/Win can change the meaning of injected Unicode in a text
        // editor. Hold the suffix until these keys have been released.
        if (Down(0x11) || Down(0x12) || Down(0x5b) || Down(0x5c)) return;
        var target = GetForegroundWindow();
        var control = FocusedControl(target);
        if (control == IntPtr.Zero || !await Task.Run(EditableFocus)) return;
        var words = delivery.Pending;
        var input = new Input[words.Length * 2];
        for (int i = 0; i < words.Length; i++)
        {
            input[i * 2] = new Input { Type = 1, Key = new KeyboardInput { Scan = words[i], Flags = 4 } };
            input[i * 2 + 1] = new Input { Type = 1, Key = new KeyboardInput { Scan = words[i], Flags = 6 } };
        }
        // Resolve the *current* editor for each batch, and recheck after
        // UI Automation returns. No clipboard access or text-field reads.
        if (disposed || target != GetForegroundWindow() || control != FocusedControl(target)) return;
        var written = SendInput((uint)input.Length, input, Marshal.SizeOf<Input>());
        delivery.Acknowledge((int)((written + 1) / 2));
    }

    private static bool EditableFocus()
    {
        try
        {
            var field = AutomationElement.FocusedElement;
            if (field is null || field.Current.IsPassword || !field.Current.IsEnabled) return false;
            if (field.TryGetCurrentPattern(ValuePattern.Pattern, out var value))
                return !((ValuePattern)value).Current.IsReadOnly;
            if (field.TryGetCurrentPattern(TextPattern.Pattern, out var text))
                return ((TextPattern)text).DocumentRange.GetAttributeValue(TextPattern.IsReadOnlyAttribute) is false;
            return field.Current.ControlType == ControlType.Edit;
        }
        catch (Exception ex) when (ex is ElementNotAvailableException or COMException or InvalidOperationException
            or UnauthorizedAccessException) { return false; }
    }

    private static IntPtr FocusedControl(IntPtr window)
    {
        if (window == IntPtr.Zero) return IntPtr.Zero;
        var info = new GuiThreadInfo { Size = Marshal.SizeOf<GuiThreadInfo>() };
        return GetGUIThreadInfo(GetWindowThreadProcessId(window, IntPtr.Zero), ref info) ? info.Focus : IntPtr.Zero;
    }

    private void Feedback(string message)
    {
        if (disposed) return;
        badge.Display(message, transient: true);
        status(message);
    }

    private void CloseWorker()
    {
        if (worker is not null)
        {
            if (!worker.HasExited) { try { worker.Kill(entireProcessTree: true); } catch (InvalidOperationException) { } }
            worker.Dispose();
            worker = null;
        }
        unloadAt = DateTimeOffset.MaxValue;
    }

    private bool CopyText(string text)
    {
        try { Clipboard.SetText(text); status("Текст скопирован"); return true; }
        catch (COMException) { status("Буфер обмена занят. Повторите копирование."); return false; }
    }
    public void Copy() { if (CanCopy) CopyText(last!); }

    public void Dispose()
    {
        disposed = true;
        timer.Stop();
        SuspendShortcut();
        capture?.Dispose();
        capture = null;
        hotkeyWindow.Dispose();
        badge.Close();
        CloseWorker();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KeyboardInput { public ushort VirtualKey, Scan; public uint Flags, Time; public IntPtr Extra; }
    [StructLayout(LayoutKind.Explicit, Size = 40)]
    private struct Input { [FieldOffset(0)] public uint Type; [FieldOffset(8)] public KeyboardInput Key; }
    [StructLayout(LayoutKind.Sequential)]
    private struct GuiThreadInfo
    {
        public int Size, Flags;
        public IntPtr Active, Focus, Capture, MenuOwner, MoveSize, Caret;
        public int Left, Top, Right, Bottom;
    }

    [DllImport("user32.dll")] private static extern bool RegisterHotKey(IntPtr window, int id, uint mods, uint key);
    [DllImport("user32.dll")] private static extern bool UnregisterHotKey(IntPtr window, int id);
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, IntPtr process);
    [DllImport("user32.dll")] private static extern bool GetGUIThreadInfo(uint thread, ref GuiThreadInfo info);
    [DllImport("user32.dll")] private static extern uint SendInput(uint count, Input[] input, int size);
}
