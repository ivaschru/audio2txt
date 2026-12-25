package ru.audio2txt.android

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioManager
import android.media.AudioRecordingConfiguration
import android.media.MediaRecorder
import android.os.Build
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.concurrent.Executor
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlin.math.sqrt

// Android 10+ может заглушить работающий AudioRecord во время звонка.
// Нули в отдельных блоках при обычной паузе не означают потерю входа.
// Проверяем только свою сессию, до release запоминаем её номер.
@android.annotation.TargetApi(29)
internal fun AudioRecord.observeSilence(executor: Executor, onSilenced: () -> Unit): AudioManager.AudioRecordingCallback {
    val session = audioSessionId
    val callback = object : AudioManager.AudioRecordingCallback() {
        override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
            if (configs.any { it.clientAudioSessionId == session && it.isClientSilenced }) onSilenced()
        }
    }
    registerAudioRecordingCallback(executor, callback)
    return callback
}

internal class PhraseSignal {
    // Уведомление приходит вне цикла чтения. После потери звука даже
    // восстановившийся вход не вернёт пропущенные слова той же фразы.
    @Volatile private var interrupted = false
    private var heard = false
    fun interrupt() { interrupted = true }
    fun checkInput() {
        check(!interrupted) { "Микрофон занят. Повторите диктовку, когда он освободится." }
    }
    fun accept(energy: Double) {
        if (energy > 0) heard = true
    }
    fun finish() {
        checkInput()
        // На старом Android уведомления нет. Отсекаем только полностью
        // нулевую фразу, без порога громкости или таймера между словами.
        check(heard) { "Нет звука с микрофона. Проверьте его и повторите диктовку." }
    }
}

/** Одна фраза принадлежит открытому полю ввода или экрану приложения.
 * Остановка выдаёт WAV для декодера, отмена только освобождает микрофон.
 * Здесь нет ни Library, ни файлов восстановления обычной записи. */
internal class VoicePhrase {
    val id = UUID.randomUUID().toString()
    @Volatile var paused = false
    @Volatile private var done = false
    fun stop() { done = true }

    @SuppressLint("MissingPermission")
    suspend fun record(meter: (Take) -> Unit): ByteArray = withContext(Dispatchers.IO) {
        val channel = AudioFormat.CHANNEL_IN_MONO
        val format = AudioFormat.ENCODING_PCM_16BIT
        val size = AudioRecord.getMinBufferSize(Wave.RATE,channel,format)
        val mic = AudioRecord(MediaRecorder.AudioSource.MIC,Wave.RATE,channel,format,maxOf(4096,size*2))
        val bytes = ByteArrayOutputStream()
        bytes.write(ByteArray(Wave.HEADER))
        val signal = PhraseSignal()
        var callback: AudioManager.AudioRecordingCallback? = null
        try {
            check(mic.state == AudioRecord.STATE_INITIALIZED) { "Не удалось открыть микрофон." }
            if (Build.VERSION.SDK_INT >= 29) {
                // В callback только ставим флаг. Микрофон освобождает тот
                // же цикл, который читает PCM, в том числе при отмене.
                callback = mic.observeSilence(Executor { it.run() }) {
                    if (!paused) signal.interrupt()
                }
            }
            val buffer = ShortArray(1024)
            var lastPause = false
            while (!done) {
                ensureActive()
                signal.checkInput()
                val hold = paused
                if (hold) {
                    if (!lastPause) {
                        if (mic.recordingState == AudioRecord.RECORDSTATE_RECORDING) mic.stop()
                        withContext(Dispatchers.Main) { meter(Take(id,true,true,seconds(bytes))) }
                    }
                    lastPause = true
                    delay(40)
                    continue
                }
                lastPause = false
                if (mic.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                    mic.startRecording()
                    check(mic.recordingState == AudioRecord.RECORDSTATE_RECORDING) { "Микрофон занят." }
                    withContext(Dispatchers.Main) { meter(Take(id,true,false,seconds(bytes))) }
                }
                // Неблокирующее чтение позволяет отменить фразу даже при
                // прерывании аудиопотока или закрытии поля другим приложением.
                val n = mic.read(buffer,0,buffer.size,AudioRecord.READ_NON_BLOCKING)
                check(n >= 0) { "Android прервал доступ к микрофону." }
                if (n == 0) { delay(25); continue }
                var energy = 0.0
                for (i in 0 until n) {
                    val sample = buffer[i].toInt()
                    bytes.write(sample)
                    bytes.write(sample shr 8)
                    energy += sample.toDouble()*sample
                }
                signal.accept(energy)
                val state = Take(id,true,false,seconds(bytes),(sqrt(energy/n)/12000).coerceAtMost(1.0))
                withContext(Dispatchers.Main) { meter(state) }
            }
        } finally {
            if (Build.VERSION.SDK_INT >= 29 && callback != null) mic.unregisterAudioRecordingCallback(callback)
            runCatching { mic.stop() }
            mic.release()
        }
        signal.finish()
        bytes.toByteArray().also { Wave.header(it.size.toLong()-Wave.HEADER).copyInto(it) }
    }
    private fun seconds(bytes: ByteArrayOutputStream) = (bytes.size()-Wave.HEADER)/(Wave.RATE*2.0)
}
