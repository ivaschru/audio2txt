using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace Audio2TXT;

/// <summary>
/// A device switch starts another part at its actual position on the same
/// stopwatch. Gaps are silence, never time removed from the other channel.
/// </summary>
internal sealed record TrackPart(string Path, TimeSpan Offset);

internal static class AudioMixer
{
    internal const int Rate = 48000;
    internal static long Frames(TimeSpan time) => (long)Math.Round(time.TotalSeconds * Rate);

    // Every reader and writer advances sequentially. Even a multi-hour
    // recording uses only the current blocks and the resampler's small state.
    public static string Render(string folder, TimeSpan duration, IReadOnlyList<TrackPart> mic,
        IReadOnlyList<TrackPart> system, IProgress<int>? progress)
    {
        long frames = Frames(duration);
        string output = Path.Combine(folder, "Audio.wav");
        string microphone = Path.Combine(folder, "Microphone.wav");
        string loopback = Path.Combine(folder, "System.wav");
        bool both = system.Count > 0;
        using (var left = new TrackReader(mic))
        using (var right = new TrackReader(system))
        using (var micFile = new PcmFile(microphone + ".part", Rate))
        using (var sysFile = both ? new PcmFile(loopback + ".part", Rate) : null)
        using (var mixFile = new PcmFile(output + ".part", Rate))
        {
            float[] a = new float[32768], b = new float[a.Length];
            int previous = -1;
            for (long start = 0; start < frames;)
            {
                int count = (int)Math.Min(a.Length, frames - start);
                left.Read(a, count, start);
                micFile.Write(a, count);
                if (both)
                {
                    right.Read(b, count, start);
                    sysFile!.Write(b, count);
                    for (int i = 0; i < count; i++) a[i] = 0.5f * (a[i] + b[i]);
                }
                mixFile.Write(a, count);
                start += count;
                int percent = (int)(99 * start / frames);
                if (percent != previous) progress?.Report(previous = percent);
            }
        }
        // WAV sizes are fixed on Dispose. Publish the playback file last.
        // On any I/O failure, the raw source segments remain recoverable.
        File.Move(microphone + ".part", microphone, true);
        if (both) File.Move(loopback + ".part", loopback, true);
        File.Move(output + ".part", output, true);
        foreach (var part in mic.Concat(system)) File.Delete(part.Path);
        progress?.Report(100);
        return output;
    }

    private sealed class TrackReader(IReadOnlyList<TrackPart> parts) : IDisposable
    {
        private int index;
        private WaveFileReader? reader;
        private ISampleProvider? samples;

        internal void Read(float[] buffer, int count, long position)
        {
            Array.Clear(buffer, 0, count);
            for (int offset = 0; offset < count && index < parts.Count;)
            {
                var current = position + offset;
                var first = Frames(parts[index].Offset);
                if (current < first)
                {
                    offset += (int)Math.Min(count - offset, first - current);
                    continue;
                }
                var until = index + 1 < parts.Count ? Frames(parts[index + 1].Offset) : long.MaxValue;
                if (reader is null)
                {
                    reader = new WaveFileReader(parts[index].Path);
                    samples = reader.ToSampleProvider();
                    if (samples.WaveFormat.SampleRate != Rate)
                        samples = new WdlResamplingSampleProvider(samples, Rate);
                }
                var n = current >= until ? 0 : samples!.Read(buffer, offset, (int)Math.Min(count - offset, until - current));
                if (n > 0) { offset += n; continue; }
                reader.Dispose();
                reader = null;
                samples = null;
                index++;
            }
        }

        public void Dispose() => reader?.Dispose();
    }

    // Write entire blocks rather than invoking a stream write per sample.
    // 48 kHz mono PCM16 fits six hours in an ordinary RIFF WAV.
    internal sealed class PcmFile(string path, int rate) : IDisposable
    {
        private readonly WaveFileWriter file = new(path, new WaveFormat(rate, 16, 1));
        private static readonly byte[] Silence = new byte[32768];
        private short[] samples = [];
        private byte[] bytes = [];
        // WASAPI может временно перестать присылать пакеты как на выходе,
        // так и на микрофоне. Если сжать этот разрыв, вернувшийся голос
        // опередит вторую дорожку. Обычный разброс времени доставки
        // сглаживаем прежним допуском, первый пакет ставим по часам.
        internal long WritePacket(float[] values, int count, TimeSpan end)
        {
            long frames = file.Length / sizeof(short);
            long missing = (long)(end.TotalSeconds * rate) - count - frames;
            if (frames == 0 || missing > rate / 6)
            {
                while (missing > 0)
                {
                    int n = (int)Math.Min(Silence.Length / sizeof(short), missing);
                    file.Write(Silence, 0, n * sizeof(short));
                    missing -= n;
                }
            }
            Write(values, count);
            return file.Length / sizeof(short);
        }

        internal void Write(float[] values, int count)
        {
            if (samples.Length < count)
            {
                samples = new short[count];
                bytes = new byte[count * 2];
            }
            for (int i = 0; i < count; i++)
                samples[i] = (short)Math.Clamp(MathF.Round(values[i] * 32768), -32768, 32767);
            Buffer.BlockCopy(samples, 0, bytes, 0, count * 2);
            file.Write(bytes, 0, count * 2);
        }
        internal void Flush() => file.Flush();
        public void Dispose() => file.Dispose();
    }
}
