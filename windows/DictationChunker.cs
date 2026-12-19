namespace Audio2TXT;

internal sealed record DictationChunk(float[] Samples, int LeadingOverlap, int TrailingOverlap);

/// <summary>
/// Port of DictationAudio.swift at macos-v1.6.8. All offsets are 16 kHz
/// frames, never bytes or wall-clock time. This keeps the two overlap counts
/// in the same units as the Python stitcher's word timestamps.
/// </summary>
internal sealed class DictationChunker(bool streaming)
{
    internal const int Rate = 16000;
    internal DictationSignal Signal { get; } = new();
    private const int Leading = Rate / 4, PreviewSilence = Rate * 3 / 5,
        Limit = 20 * Rate, ShortPause = Rate * 12 / 100, PauseSearch = 2 * Rate,
        Context = Rate * 3 / 2, RetainedPause = 2 * Rate;
    private readonly List<float> preRoll = new(Leading);
    private readonly List<float> speech = [];
    private bool previewed;
    private int silence, leadingOverlap;
    private int? lastPause;

    public DictationChunk? Append(ReadOnlySpan<float> samples)
    {
        if (samples.IsEmpty) return null;
        float energy = 0;
        foreach (float sample in samples) energy += sample * sample;
        energy /= samples.Length;
        Signal.Append(energy, samples.Length);
        bool signal = energy >= 0.000009f;
        bool longPause = previewed && silence >= RetainedPause;
        if (!signal && (speech.Count == 0 || longPause))
        {
            // Preserve a quiet word onset, but never grow the queue with
            // minutes of silence while the dictation key remains held.
            preRoll.AddRange(samples);
            if (preRoll.Count > Leading) preRoll.RemoveRange(0, preRoll.Count - Leading);
            return null;
        }
        if (speech.Count == 0 || longPause)
        {
            speech.AddRange(preRoll);
            preRoll.Clear();
        }
        speech.AddRange(samples);
        silence = signal ? 0 : silence + samples.Length;
        if (previewed && !signal) return null;
        previewed = false;
        if (streaming && silence >= PreviewSilence)
        {
            // A thinking pause does not imply the end of a sentence. Replay
            // the tail so the model can decide punctuation with more context.
            previewed = true;
            return Split(speech.Count, Math.Min(Context, speech.Count));
        }
        if (silence >= ShortPause) lastPause = speech.Count - silence / 2;
        if (speech.Count < Limit) return null;
        if (lastPause is int pause && pause >= Limit - PauseSearch) return Split(pause, Context);
        // Without a pause, put speech on both sides of the 20 second
        // boundary and let the stitcher resolve the shared three seconds.
        return speech.Count >= Limit + Context ? Split(speech.Count, 2 * Context) : null;
    }

    public DictationChunk? Finish()
    {
        if (speech.Count == 0) return null;
        // A release after a preview flushes any withheld words without a
        // second pass over silence. An overlap-only chunk is intentional.
        if (previewed) speech.RemoveRange(leadingOverlap, speech.Count - leadingOverlap);
        return Split(speech.Count, 0);
    }

    private DictationChunk Split(int end, int overlap)
    {
        var samples = new float[end];
        speech.CopyTo(0, samples, 0, end);
        var chunk = new DictationChunk(samples, leadingOverlap, overlap);
        speech.RemoveRange(0, end - overlap);
        silence = Math.Min(silence, speech.Count);
        lastPause = null;
        leadingOverlap = overlap;
        return chunk;
    }
}

/// <summary>Separate the whole dictation from the suffix yet to be posted.</summary>
internal sealed class DictationDelivery
{
    internal string Full { get; private set; } = "";
    internal int Posted { get; private set; }
    internal string Pending => Full[Posted..];
    internal void Append(string phrase)
    {
        // A worker fragment includes its separators, including when a
        // replacement phrase spans two overlapping recognition chunks.
        Full += phrase;
    }
    internal void Acknowledge(int characters) => Posted += characters;
}

// Считаем один раз по входному потоку, до отсечения тишины и повторов
// контекста на стыках. От микрофона остаётся только три секунды уровней.
// Блокировка нужна для чтения снимка из WPF при записи в потоке NAudio.
internal sealed class DictationSignal
{
    internal const int Columns = 60;
    private const int Interval = DictationChunker.Rate / 20;
    private readonly float[] levels = new float[Columns];
    private long frames;
    private int head;
    private float peak;

    internal void Append(float energy, int count)
    {
        lock (levels)
        {
            while (count > 0)
            {
                int step = Math.Min(count, Interval - (int)(frames % Interval));
                peak = Math.Max(peak, energy);
                frames += step;
                count -= step;
                if (frames % Interval != 0) continue;
                levels[head] = peak;
                head = (head + 1) % Columns;
                peak = 0;
            }
        }
    }

    internal (TimeSpan Elapsed, float[] Levels) Read()
    {
        lock (levels)
        {
            var snapshot = new float[Columns];
            Array.Copy(levels, head, snapshot, 0, Columns - head);
            Array.Copy(levels, 0, snapshot, Columns - head, head);
            return (TimeSpan.FromSeconds((double)frames / DictationChunker.Rate), snapshot);
        }
    }
}
