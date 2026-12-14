using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.ML.OnnxRuntime;
using SherpaOnnx;

namespace Audio2TXT;

/// <summary>
/// CPU counterpart of NativeInference/Inference.mm. The web workers own
/// the segmentation, token stitching, speaker history and overlap policy.
/// This class can only run the three fixed graphs packaged for this release.
/// </summary>
internal sealed class NativeInference(string resources, string models, string hotwords = "") : IDisposable
{
    private readonly object speechLock = new(), voicesLock = new();
    private OfflineRecognizer? speech;
    private InferenceSession? diarization, separator;
    private bool closed;

    // As on Mac, graph metadata and tensors have independent lifecycles.
    // External offsets inside the release graphs refer to the unmodified
    // downloads next to them. Hard links avoid a second copy of the weights.
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "CreateHardLinkW", ExactSpelling = true)]
    private static extern bool LinkWindows(string alias, string original, IntPtr reserved);
    [DllImport("libc", EntryPoint = "link")]
    private static extern int LinkUnix(string original, string alias);

    private T LoadGraph<T>(string graph, string weights, Func<string, T> load)
    {
        var directory = Directory.CreateTempSubdirectory("Audio2TXT-graphs-");
        try
        {
            string target = Path.Combine(directory.FullName, graph);
            File.Copy(Path.Combine(resources, "Graphs", graph), target);
            var original = Path.Combine(models, weights);
            var alias = Path.Combine(directory.FullName, Path.GetFileName(weights));
            bool linked = OperatingSystem.IsWindows() ? LinkWindows(alias, original, IntPtr.Zero)
                : LinkUnix(original, alias) == 0;
            if (!linked)
            {
                // A redirected TEMP can live on another drive without NTFS
                // hard links. Copy only this one verified file in that case.
                File.Copy(original, alias);
            }
            return load(target);
        }
        finally { directory.Delete(recursive: true); }
    }

    private OfflineRecognizer StartSpeech(string encoder)
    {
        var config = new OfflineRecognizerConfig();
        config.FeatConfig.SampleRate = 16000;
        config.FeatConfig.FeatureDim = 64;
        config.ModelConfig.Transducer.Encoder = encoder;
        config.ModelConfig.Transducer.Decoder = Path.Combine(models, "decoder.onnx");
        config.ModelConfig.Transducer.Joiner = Path.Combine(models, "joiner.onnx");
        config.ModelConfig.Tokens = Path.Combine(models, "tokens.txt");
        config.ModelConfig.ModelType = "nemo_transducer";
        config.ModelConfig.Provider = "cpu";
        config.ModelConfig.NumThreads = 3;
        config.DecodingMethod = "greedy_search";
        if (hotwords.Length > 0)
        {
            // Подсказки действуют и на обычный проход, и на разбор перебиваний.
            // Sherpa читает UTF-8 без BOM при создании модели. LoadGraph затем
            // удалит файл вместе с временным графом, в том числе при ошибке.
            var file = Path.Combine(Path.GetDirectoryName(encoder)!, "hints.txt");
            File.WriteAllText(file, hotwords + "\n");
            config.ModelConfig.ModelingUnit = "bpe";
            config.ModelConfig.BpeVocab = Path.Combine(resources, "Dictation", "bpe.vocab");
            config.HotwordsFile = file;
            config.HotwordsScore = 1.5f;
            config.DecodingMethod = "modified_beam_search";
        }
        return new OfflineRecognizer(config);
    }

    private string Decode(float[] pcm)
    {
        lock (speechLock)
        {
            ObjectDisposedException.ThrowIf(closed, this);
            speech ??= LoadGraph("gigaam.onnx", "encoder.int8.onnx", StartSpeech);
            using var stream = speech.CreateStream();
            stream.AcceptWaveform(16000, pcm);
            speech.Decode(stream);
            var result = stream.Result;
            // Do not collapse token whitespace. The JS worker uses it to
            // recover word boundaries and punctuation on the 40 ms grid.
            return JsonSerializer.Serialize(new { text = result.Text, tokens = result.Tokens, timestamps = result.Timestamps });
        }
    }

    private static InferenceSession OpenSession(string path, int threads)
    {
        using var options = new SessionOptions { IntraOpNumThreads = threads };
        options.AddSessionConfigEntry("session.intra_op.allow_spinning", "0");
        return new InferenceSession(path, options);
    }

    private object RunModel(JsonElement job, bool separate)
    {
        lock (voicesLock)
        {
            ObjectDisposedException.ThrowIf(closed, this);
            // Once overlap processing begins, the speaker history is already
            // frozen in JS. Release that graph before allocating Conv-TasNet.
            if (separate)
            {
                diarization?.Dispose();
                diarization = null;
                separator ??= OpenSession(Path.Combine(models, "convtasnet-da50e0f", "convtasnet_16k.onnx"), 3);
            }
            else
                diarization ??= LoadGraph("nemotron.onnx", "nemotron-353b6f8/model_quantized.onnx_data",
                    path => OpenSession(path, 2));
            string[] names = separate ? ["mixture"] : ["input_features", "cached_embeds", "attention_mask"];
            string[] results = separate ? ["sources"] : ["logits", "chunk_embeds", "silence_embeds"];
            var inputs = job.GetProperty("inputs");
            var tensors = new List<OrtValue>();
            try
            {
                for (int i = 0; i < names.Length; i++)
                {
                    var bytes = inputs[i].GetProperty("data").GetBytesFromBase64();
                    var shape = inputs[i].GetProperty("dims").Deserialize<long[]>()!;
                    // ORT must see a real empty tensor for the first history
                    // window. Only the attention mask is int64.
                    tensors.Add(i == 2
                        ? OrtValue.CreateTensorValueFromMemory<long>(MemoryMarshal.Cast<byte, long>(bytes).ToArray(), shape)
                        : OrtValue.CreateTensorValueFromMemory<float>(MemoryMarshal.Cast<byte, float>(bytes).ToArray(), shape));
                }
                using var options = new RunOptions();
                using var output = (separate ? separator : diarization)!.Run(options, names, tensors, results);
                return output.Select(value => new
                {
                    dims = value.GetTensorTypeAndShape().Shape,
                    data = Convert.ToBase64String(MemoryMarshal.AsBytes(value.GetTensorDataAsSpan<float>()))
                }).ToArray();
            }
            finally { foreach (var tensor in tensors) tensor.Dispose(); }
        }
    }

    // Speech and speaker recognition may run concurrently. Correlate each
    // reply with exactly one request from the current WebView, never a path
    // or an executable supplied by the page.
    internal string Reply(JsonElement message)
    {
        int id = message.GetProperty("id").GetInt32();
        try
        {
            var job = message.GetProperty("job");
            string? kind = job.GetProperty("kind").GetString();
            object result = kind == "speech"
                ? Decode(MemoryMarshal.Cast<byte, float>(job.GetProperty("samples").GetBytesFromBase64()).ToArray())
                : RunModel(job, kind == "separate");
            return JsonSerializer.Serialize(new { id, result });
        }
        catch (Exception ex) { return JsonSerializer.Serialize(new { id, error = ex.Message }); }
    }

    public void Dispose()
    {
        // A failed sibling worker can finish after the page sends "error".
        // Never dispose a native session while Decode/Run is inside it.
        lock (speechLock)
        lock (voicesLock)
        {
            closed = true;
            speech?.Dispose();
            diarization?.Dispose();
            separator?.Dispose();
        }
    }
}
