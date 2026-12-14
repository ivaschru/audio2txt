package ru.audio2txt.android

import android.media.MediaExtractor
import android.media.MediaFormat
import java.io.File
import java.io.IOException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

// Расширение ненадёжно. Например, Android может присвоить имя original.m4a
// импорту без имени. Отправляем оригинал только после проверки самих дорожек.
// Если Android не понимает контейнер, его ещё может прочитать встроенный FFmpeg.
private fun audioOnly(source: File): Boolean {
    val media = MediaExtractor()
    return try {
        media.setDataSource(source.absolutePath)
        media.trackCount > 0 && (0 until media.trackCount).all { track ->
            media.getTrackFormat(track).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
        }
    } catch (_: IOException) { false }
    catch (_: RuntimeException) { false }
    finally { media.release() }
}

/** До первого сетевого запроса выбираем файл, по которому загрузчик посчитает
 * размер, SHA-256 и смещения частей. WAV из первого потока воспроизводится
 * побайтно при повторной попытке и позволяет продолжать прерванную загрузку. */
class UploadAudio(
    private val cache: File,
    private val extract: suspend (File, File, Progress) -> Unit,
    private val isAudioOnly: (File) -> Boolean = ::audioOnly
) {
    suspend fun <T> withAudio(source: File, report: Progress, send: suspend (File) -> T): T {
        if (isAudioOnly(source)) return send(source)
        report("Извлечение звука", 0)
        val wav = File.createTempFile("upload-", ".wav", cache)
        try {
            extract(source, wav, report)
            currentCoroutineContext().ensureActive()
            return send(wav)
        } finally {
            // Отмена и ошибка чтения тоже удаляют временную копию. Подменять
            // её видео при ошибке нельзя, иначе на сервер попадёт изображение.
            wav.delete()
        }
    }
}
