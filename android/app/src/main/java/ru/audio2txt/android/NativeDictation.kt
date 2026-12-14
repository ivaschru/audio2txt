package ru.audio2txt.android

import android.content.Context
import com.k2fsa.sherpa.onnx.FeatureConfig
import com.k2fsa.sherpa.onnx.OfflineModelConfig
import com.k2fsa.sherpa.onnx.OfflineRecognizer
import com.k2fsa.sherpa.onnx.OfflineRecognizerConfig
import com.k2fsa.sherpa.onnx.OfflineTransducerModelConfig
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject

/** A single native recognizer for one job with hints. The common worker keeps
 * the audio windowing and timestamps. Only a PCM block crosses the bridge. */
internal class NativeDictation(private val context: Context, private val models: Models, private val hotwords: String) {
    private var recognizer: OfflineRecognizer? = null
    private var closed = false

    @Synchronized fun recognize(encoded: String): JSONObject {
        check(!closed) { "Распознавание уже завершено." }
        val model = recognizer ?: openModel().also { recognizer = it }
        // The worker sends its little-endian Float32 view, including only
        // samples belonging to this recognition window.
        val floats = ByteBuffer.wrap(Base64.getDecoder().decode(encoded))
            .order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
        val samples = FloatArray(floats.remaining())
        floats.get(samples)
        val stream = model.createStream()
        try {
            stream.acceptWaveform(samples, 16000)
            model.decode(stream)
            val result = model.getResult(stream)
            return obj("text" to result.text, "tokens" to JSONArray(result.tokens.toList()),
                "timestamps" to JSONArray(result.timestamps.toList()))
        } finally {
            stream.release()
        }
    }

    private fun openModel(): OfflineRecognizer {
        // Sherpa loads its dictionary and the context graph at construction.
        // Leave no plaintext copy in the app cache after this call returns.
        val directory = Files.createTempDirectory(context.cacheDir.toPath(), "dictation-").toFile()
        try {
            val vocab = directory.resolve("bpe.vocab")
            context.assets.open("engine/bpe.vocab").use { input -> vocab.outputStream().use { input.copyTo(it) } }
            val hints = directory.resolve("hints.txt")
            hints.writeText(hotwords + "\n")
            return OfflineRecognizer(config = OfflineRecognizerConfig().apply {
                featConfig = FeatureConfig(sampleRate = 16000, featureDim = 64)
                modelConfig = OfflineModelConfig(
                    transducer = OfflineTransducerModelConfig(
                        encoder = models.speechModel("encoder.int8.onnx").path,
                        decoder = models.speechModel("decoder.onnx").path,
                        joiner = models.speechModel("joiner.onnx").path
                    ),
                    tokens = models.speechModel("tokens.txt").path,
                    modelType = "nemo_transducer",
                    modelingUnit = "bpe",
                    bpeVocab = vocab.path,
                    numThreads = 1
                )
                decodingMethod = "modified_beam_search"
                hotwordsFile = hints.path
                hotwordsScore = 1.5f
            })
        } finally {
            directory.deleteRecursively()
        }
    }

    @Synchronized fun close() {
        // Cancellation can arrive on the UI thread during native decode.
        // Wait for that block on an I/O thread before destroying the model.
        closed = true
        recognizer?.release()
        recognizer = null
    }
}
