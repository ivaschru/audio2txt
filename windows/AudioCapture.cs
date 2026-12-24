using System.Diagnostics;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace Audio2TXT;

// В настройках проверяем тот же WASAPI loopback, что и при записи. Опрос
// громкости устройства не подтвердил бы, что звук пришёл именно в захват.
// В файл ничего не пишем. Поток WPF забирает только пик за последний такт.
internal sealed class SystemAudioProbe : IDisposable
{
    private readonly MMDevice endpoint;
    private readonly WasapiLoopbackCapture capture;
    private readonly object gate = new();
    private float peak;
    private volatile string? failure;

    public SystemAudioProbe()
    {
        using var devices = new MMDeviceEnumerator();
        endpoint = devices.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
        try { capture = new WasapiLoopbackCapture(endpoint); }
        catch { endpoint.Dispose(); throw; }
        try
        {
            var source = new BufferedWaveProvider(capture.WaveFormat) { ReadFully = false };
            var samples = source.ToSampleProvider();
            var buffer = new float[4096];
            capture.DataAvailable += (_, packet) =>
            {
                source.AddSamples(packet.Buffer, 0, packet.BytesRecorded);
                int count;
                float high = 0;
                while ((count = samples.Read(buffer, 0, buffer.Length)) > 0)
                    for (int i = 0; i < count; i++) high = Math.Max(high, Math.Abs(buffer[i]));
                lock (gate) peak = Math.Max(peak, high);
            };
            capture.RecordingStopped += (_, e) => failure = e.Exception?.Message ?? "Устройство отключено.";
            capture.StartRecording();
        }
        catch { Dispose(); throw; }
    }

    public string? Failure => failure;
    public float TakePeak()
    {
        lock (gate)
        {
            var value = peak;
            peak = 0;
            return value;
        }
    }

    public void Dispose()
    {
        capture.Dispose();
        endpoint.Dispose();
    }
}

internal sealed class AudioCapture
{
    private readonly MMDeviceEnumerator devices = new();
    private readonly Stopwatch time = new();
    private readonly string folder;
    private readonly List<Channel> channels = [];
    private readonly List<TrackPart> microphone = [], system = [];
    private readonly bool systemAudio;
    private bool stopping;
    private Task? switching;
    private long nextDeviceCheck;
    public Exception? Failure { get; private set; }
    public double MicrophoneLevel => channels.FirstOrDefault(x => x.IsMic)?.Level ?? 0;
    public double SystemLevel => channels.FirstOrDefault(x => !x.IsMic)?.Level ?? 0;
    public TimeSpan Elapsed => time.Elapsed;

    public AudioCapture(string folder, bool systemAudio)
    {
        this.folder = Directory.CreateDirectory(folder).FullName;
        this.systemAudio = systemAudio;
    }

    public async Task StartAsync()
    {
        time.Start();
        try
        {
            StartChannel(DataFlow.Capture);
            if (systemAudio) StartChannel(DataFlow.Render);
        }
        catch
        {
            stopping = true;
            time.Stop();
            await CloseChannelsAsync();
            throw;
        }
    }

    private void StartChannel(DataFlow flow)
    {
        var device = devices.GetDefaultAudioEndpoint(flow, Role.Multimedia);
        bool mic = flow == DataFlow.Capture;
        var parts = mic ? microphone : system;
        var path = Path.Combine(folder, $"{(mic ? "Mic" : "Output")}-{parts.Count:D3}.wav");
        var part = new TrackPart(path, time.Elapsed);
        Channel channel;
        try { channel = new Channel(device, mic, part, time); }
        catch { device.Dispose(); throw; }
        parts.Add(part);
        channels.Add(channel);
        channel.Start();
    }

    public void CheckDevices()
    {
        if (stopping || switching is { IsCompleted: false } || time.ElapsedMilliseconds < nextDeviceCheck) return;
        nextDeviceCheck = time.ElapsedMilliseconds + 1000;
        switching = UpdateDevicesAsync();
    }

    private async Task UpdateDevicesAsync()
    {
        try
        {
            foreach (var channel in channels.ToArray())
            {
                if (stopping) return;
                var flow = channel.IsMic ? DataFlow.Capture : DataFlow.Render;
                using var device = devices.GetDefaultAudioEndpoint(flow, Role.Multimedia);
                if (device.ID == channel.DeviceId)
                {
                    if (channel.Failure is { } error) throw error;
                    continue;
                }
                // Independent endpoints share one clock. Rotate just the one
                // Windows switched, preserving all samples in its old part.
                channels.Remove(channel);
                channel.Stop();
                await channel.CloseAsync();
                if (!stopping) StartChannel(flow);
            }
        }
        catch (Exception ex) { Failure ??= ex; }
    }

    private async Task CloseChannelsAsync()
    {
        try
        {
            foreach (var channel in channels) channel.Stop();
            await Task.WhenAll(channels.Select(channel => channel.CloseAsync()));
            Failure ??= channels.Select(c => c.Failure).FirstOrDefault(ex => ex is not null);
        }
        finally { devices.Dispose(); }
    }

    public async Task<string> StopAsync(IProgress<int>? progress = null)
    {
        stopping = true;
        // Freeze both the UI and the target number of frames *before*
        // waiting for final WASAPI packets, endpoint teardown and disk I/O.
        time.Stop();
        if (switching is not null) await switching;
        await CloseChannelsAsync();
        if (microphone.Concat(system).All(p => new FileInfo(p.Path).Length <= 46))
            throw new InvalidOperationException("Не получено аудио. Отдельные дорожки сохранены в папке записи.");
        return await Task.Run(() => AudioMixer.Render(folder, Elapsed, microphone, system, progress));
    }

    private sealed class Channel
    {
        private readonly MMDevice endpoint;
        private readonly WasapiCapture capture;
        private readonly AudioMixer.PcmFile file;
        private readonly Stopwatch clock;
        private readonly TrackPart part;
        private readonly BufferedWaveProvider source;
        private readonly ISampleProvider samples;
        private readonly int rate, channels;
        private readonly float[] silence = new float[16384];
        private float[] interleaved = [], mono = [];
        private readonly TaskCompletionSource stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private long frames, flushed, lastPacket;
        private float peak;
        public Exception? Failure { get; private set; }
        public string DeviceId { get; }
        public bool IsMic { get; }
        public float Level => Environment.TickCount64 - Volatile.Read(ref lastPacket) < 400 ? Volatile.Read(ref peak) : 0;

        public Channel(MMDevice device, bool mic, TrackPart part, Stopwatch clock)
        {
            IsMic = mic;
            endpoint = device;
            DeviceId = device.ID;
            this.clock = clock;
            this.part = part;
            capture = mic ? new WasapiCapture(device) : new WasapiLoopbackCapture(device);
            var format = capture.WaveFormat;
            // Keep the native sample rate until mixing, while converting
            // float/PCM and multichannel packets into compact mono blocks.
            rate = format.SampleRate;
            channels = format.Channels;
            source = new BufferedWaveProvider(format) { ReadFully = false };
            samples = source.ToSampleProvider();
            file = new AudioMixer.PcmFile(part.Path, rate);
            capture.DataAvailable += Write;
            capture.RecordingStopped += (_, e) => { Failure ??= e.Exception; stopped.TrySetResult(); };
        }

        public void Start()
        {
            try { capture.StartRecording(); }
            catch (Exception ex) { Failure = ex; stopped.TrySetResult(); throw; }
        }

        private void Write(object? sender, WaveInEventArgs packet)
        {
            try
            {
                if (packet.BytesRecorded == 0) return;
                int count = packet.BytesRecorded / source.WaveFormat.BlockAlign;
                if (mono.Length < count)
                {
                    mono = new float[count];
                    interleaved = new float[count * channels];
                }
                source.AddSamples(packet.Buffer, 0, packet.BytesRecorded);
                count = samples.Read(interleaved, 0, count * channels) / channels;
                float highest = 0;
                for (int i = 0; i < count; i++)
                {
                    float sum = 0;
                    for (int c = 0; c < channels; c++) sum += interleaved[i * channels + c];
                    mono[i] = sum / channels;
                    highest = Math.Max(highest, Math.Abs(mono[i]));
                }
                Volatile.Write(ref peak, Math.Min(highest, 1));
                Volatile.Write(ref lastPacket, Environment.TickCount64);
                // WASAPI loopback may emit no packets during silence. Align a
                // resumed signal with the microphone on the monotonic timeline.
                var expected = (long)((clock.Elapsed - part.Offset).TotalSeconds * rate) - count;
                if (frames == 0 || (!IsMic && expected - frames > rate / 6))
                {
                    while (frames < expected)
                    {
                        var n = (int)Math.Min(silence.Length, expected - frames);
                        file.Write(silence, n);
                        frames += n;
                    }
                }
                file.Write(mono, count);
                frames += count;
                // Refresh the RIFF header periodically. Closed portions can
                // be opened even if the machine loses power during a meeting.
                if (frames - flushed >= 5L * rate) { file.Flush(); flushed = frames; }
            }
            catch (Exception ex) { Failure ??= ex; capture.StopRecording(); }
        }

        public void Stop()
        {
            if (stopped.Task.IsCompleted) return;
            try { capture.StopRecording(); }
            catch (Exception ex) { Failure ??= ex; stopped.TrySetResult(); }
        }

        public async Task CloseAsync()
        {
            try { await stopped.Task; }
            finally { file.Dispose(); capture.Dispose(); endpoint.Dispose(); }
        }
    }
}
