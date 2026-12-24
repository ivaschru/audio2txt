package ru.audio2txt.android

import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import okhttp3.Call
import okhttp3.Response
import okhttp3.OkHttpClient
import okhttp3.Request

fun File.sha256(checkActive: () -> Unit = {}): String {
    val digest = MessageDigest.getInstance("SHA-256")
    inputStream().buffered().use { input ->
        val buffer = ByteArray(256 * 1024)
        while (true) {
            checkActive()
            val n = input.read(buffer)
            if (n == -1) break
            digest.update(buffer,0,n)
        }
    }
    return digest.digest().joinToString("") { "%02x".format(it.toInt() and 255) }
}

typealias Progress = (String, Int) -> Unit

// Процент считаем по исходным байтам, а не по округлённым мегабайтам.
// Если осталась маленькая конфигурация, показываем её в КБ или байтах.
internal fun modelDownloadProgress(bytes: Long, total: Long): Work {
    val (unit, suffix) = when {
        total >= 1_000_000 -> 1_000_000L to "МБ"
        total >= 1_000 -> 1_000L to "КБ"
        else -> 1L to "Б"
    }
    val percent = (100 * bytes / total).toInt().coerceAtMost(99)
    return Work("Загрузка моделей · ${bytes / unit} из ${total / unit} $suffix", percent = percent)
}

/** Files are published into a private, versioned directory by atomic rename
 * only after the actual digest matches. The runtime cannot request a generic
 * path. A changed model release gets a different directory and checksum. */
class Models(private val root: File,
             private val http: Call.Factory = OkHttpClient.Builder().readTimeout(90,TimeUnit.SECONDS).build()) {
    private data class Weight(val path: String, val size: Long, val sha: String)
    private val giga = "gigaam-weight-only-27/"
    private val nemo = "nemotron-353b6f8/"
    private val recognition = listOf(
        Weight(giga+"encoder.int8.onnx",240022933,"64285c1aa63d8d7494e3c823d736e6c669f2bd7cac9368645de8ac48882d727c"),
        Weight(giga+"decoder.onnx",4600192,"556831dbabe2e889d1ec3cfa7e28a3e246ad675fca43639542bd2816a2e88ad2"),
        Weight(giga+"joiner.onnx",2712926,"7f827da91e0663858b729100c6ee729ed6ad767d3d5f558cae2a9eafda77bd37"),
        Weight(giga+"tokens.txt",9982,"4af4f59269ff664ea6a55838b12fa0cb5e07bd5e019202b4d38b3fbc9275e923")
    )
    private val voices = listOf(
        Weight(nemo+"config.json",1623,"a758bf59867e27a7d92cf7a9149cae6dfc212b408b2ba74bfb87994708a803c5"),
        Weight(nemo+"processor_config.json",623,"91726746788a024a2f0f2f699a6c3667f0d74e6a0e9288fc44fe3018e23af68e"),
        Weight(nemo+"model_quantized.onnx",364375,"fff7d18c7439c9fdc1c6c4dfec924cb42d3344264ca879780dfaf7ee886e6c1e"),
        Weight(nemo+"model_quantized.onnx_data",120479872,"002d7483e1c865c35c82220fdb378f185ff213c6d35922b38ae421c8ec72c338"),
        Weight("convtasnet-da50e0f/convtasnet_16k.onnx",20154131,"22185d8e13bf5251c0eeab09e52099ac76c063cd9a5e5df1f5c242f535f6f151")
    )
    // Оформление относится только к диктовке. Ни обычная запись, ни
    // локальный HTTP-сервер движка не должны запрашивать этот файл.
    private val editor = Weight("editor-v11.onnx",117536823,
        "36659b9ffb19c156d6cbde4eca712cca0cef170d5c01526efd1ad849b1a80160")
    val editorFile: File? get() = if (present(editor)) File(root,editor.path) else null
    private val all = recognition + voices
    private fun present(w: Weight) = File(root,w.path).length() == w.size
    fun ready(speakers: Boolean) = (if (speakers) all else recognition).all(::present)
    fun missing() = buildList {
        if (!ready(false)) add("GigaAM")
        if (voices.any { it.path.startsWith(nemo) && !present(it) }) add("Nemotron")
        if (voices.any { !it.path.startsWith(nemo) && !present(it) }) add("ConvTasNet")
    }
    internal fun speechModel(name: String): File =
        asset(giga + name) ?: throw IOException("Файл локальной модели GigaAM недоступен.")
    fun asset(path: String): File? = all.firstOrNull { it.path == path && present(it) }?.let { File(root,it.path) }

    // execute и read блокируют поток ввода-вывода даже после отмены Job.
    // Подписываемся до первого чтения. Дочерняя корутина закрывает именно
    // этот запрос, а служба дождётся выхода из use перед повторной загрузкой.
    private suspend fun Call.readModel(consume: (Response) -> Unit) = coroutineScope {
        val call = this@readModel
        val watcher = launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                awaitCancellation()
            } finally {
                // При штатном завершении снимаем только подписку. Завершённый
                // HTTP-запрос не должен получить событие отмены от OkHttp.
                if (!this@coroutineScope.isActive) call.cancel()
            }
        }
        try {
            call.execute().use(consume)
        } catch (failure: IOException) {
            // OkHttp сообщает о закрытом сокете как об ошибке ввода-вывода.
            // Отмена пользователем не должна показывать сетевую ошибку.
            ensureActive()
            throw failure
        } finally {
            watcher.cancel()
        }
    }

    /** Resume incomplete downloads after cancellation, including when a CDN
     * ignores Range and returns the full object. Never append a 200 response.
     * Hashing the complete candidate also validates the prefix from disk. */
    suspend fun download(speakers: Boolean, includeEditor: Boolean = false, report: Progress) {
        val selected = if (speakers) all else recognition
        val missing = (if (includeEditor) selected + editor else selected).filterNot(::present)
        val total = missing.sumOf { it.size }
        var done = 0L
        var last: Work? = null
        fun update(received: Long) {
            val current = modelDownloadProgress(received.coerceAtMost(total), total)
            if (current != last) {
                report(current.label, current.percent)
                last = current
            }
        }
        val context = currentCoroutineContext()
        for (weight in missing) {
            context.ensureActive()
            val dest = File(root, weight.path)
            dest.parentFile!!.mkdirs()
            val temp = File(dest.parentFile,dest.name+".part")
            val offset = temp.length()
            // При докачке сохранённая часть входит в тот же объём один раз.
            update(done + offset)
            if (offset < weight.size) {
                val url = if (weight == editor)
                    "https://github.com/ivaschru/audio2txt/releases/download/dictation-editor-v11/" + editor.path
                else "https://audio2txt.ru/audio/local-assets/model/" + weight.path
                val request = Request.Builder().url(url)
                    .header("Accept-Encoding","identity").apply {
                        if (offset > 0) header("Range","bytes=$offset-")
                    }.build()
                http.newCall(request).readModel { response ->
                    if (!response.isSuccessful) throw IOException("Не удалось скачать модель. Код HTTP " + response.code)
                    val from = if (response.code == 206) offset else 0L
                    if (response.code == 206 && response.header("Content-Range")?.startsWith("bytes $from-") != true)
                        throw IOException("Сайт вернул другую часть модели. Повторите загрузку.")
                    RandomAccessFile(temp,"rw").use { out ->
                        out.setLength(from)
                        out.seek(from)
                        val stream = checkNotNull(response.body).byteStream()
                        val buffer = ByteArray(128*1024)
                        while (true) {
                            context.ensureActive()
                            val n = stream.read(buffer)
                            if (n == -1) break
                            out.write(buffer,0,n)
                            update(done + out.filePointer)
                        }
                        out.fd.sync()
                    }
                }
            }
            context.ensureActive()
            if (temp.length() < weight.size) throw IOException("Загрузка прервалась. Продолжите её в настройках.")
            if (temp.sha256 { context.ensureActive() } != weight.sha) {
                temp.delete()
                throw IOException("Модель не прошла проверку. Скачайте её снова.")
            }
            context.ensureActive()
            dest.replaceWith(temp)
            done += weight.size
        }
        context.ensureActive()
        report("Модели готовы", 100)
    }
}
