package ru.audio2txt.android

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import java.io.ByteArrayOutputStream
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlin.math.sqrt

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
        try {
            check(mic.state == AudioRecord.STATE_INITIALIZED) { "Не удалось открыть микрофон." }
            val buffer = ShortArray(1024)
            var lastPause = false
            while (!done) {
                ensureActive()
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
                val state = Take(id,true,false,seconds(bytes),(sqrt(energy/n)/12000).coerceAtMost(1.0))
                withContext(Dispatchers.Main) { meter(state) }
            }
        } finally {
            runCatching { mic.stop() }
            mic.release()
        }
        check(bytes.size() > Wave.HEADER) { "В записи нет звука." }
        bytes.toByteArray().also { Wave.header(it.size.toLong()-Wave.HEADER).copyInto(it) }
    }
    private fun seconds(bytes: ByteArrayOutputStream) = (bytes.size()-Wave.HEADER)/(Wave.RATE*2.0)
}
