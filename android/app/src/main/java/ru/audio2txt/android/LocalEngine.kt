package ru.audio2txt.android

import android.annotation.SuppressLint
import android.content.Context
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FilterInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.Base64
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import org.json.JSONObject

const val UI_ORIGIN = "https://appassets.androidplatform.net"
const val UI_PAGE = "$UI_ORIGIN/ui/index.html"
/** The engine serves model requests on IO threads. Serve exactly
 * the requested range: the shared model reader validates Content-Range as
 * well as the actual bytes. Never let a final read run into the next part. */
class WindowStream(input: InputStream, private var left: Long) : FilterInputStream(input) {
    override fun read(): Int {
        if (left <= 0) return -1
        val value = super.read()
        if (value >= 0) left--
        return value
    }
    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (len == 0) return 0
        if (left <= 0) return -1
        val n = super.read(b,off,minOf(len.toLong(),left).toInt())
        if (n > 0) left -= n
        return n
    }
    override fun available() = minOf(left,super.available().toLong()).toInt()
}

/** Only the packaged interface can send native UI commands. Worker
 * subrequests are served separately, without access to this bridge. */
open class PackagedClient(private val context: Context) : WebViewClient() {
    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true

    private fun missing() = WebResourceResponse("text/plain","utf-8",404,"Not Found",
        emptyMap(),ByteArrayInputStream(ByteArray(0)))

    override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse {
        val url = request.url
        val path = url.path ?: return missing()
        if (request.method != "GET" || url.scheme != "https" ||
            url.encodedAuthority != UI_ORIGIN.removePrefix("https://") || !path.startsWith("/ui/") ||
            ".." in url.pathSegments || '\\' in path) return missing()
        val type = when (path.substringAfterLast('.')) {
            "js" -> "text/javascript"
            "html" -> "text/html"
            "css" -> "text/css"
            "svg" -> "image/svg+xml"
            else -> return missing()
        }
        return try {
            WebResourceResponse(type,"UTF-8",200,"OK",mapOf("Cache-Control" to "no-store"),
                context.assets.open(path.removePrefix("/")))
        } catch (_: IOException) { missing() }
    }
}

@SuppressLint("SetJavaScriptEnabled")
fun WebView.localOnly(client: WebViewClient) {
    settings.apply {
        javaScriptEnabled = true
        allowFileAccess = false
        allowContentAccess = false
        javaScriptCanOpenWindowsAutomatically = false
        cacheMode = WebSettings.LOAD_NO_CACHE
        domStorageEnabled = true
    }
    webViewClient = client
}

data class Recognized(val document: Transcript, val duration: Long)

class LocalEngine(private val app: Context, private val models: Models) {
    internal suspend fun run(file: File, speakers: Boolean, dictation: Boolean,
                             dictionary: DictationDictionary, report: Progress) =
        recognize(file,null,speakers,dictation,dictionary,report)

    internal suspend fun dictate(wav: ByteArray, dictionary: DictationDictionary) =
        recognize(null,wav,false,true,dictionary) { _,_ -> }.document.cues.joinToString(" ") { it.text }

    private suspend fun recognize(file: File?, phrase: ByteArray?, speakers: Boolean, dictation: Boolean,
                                  dictionary: DictationDictionary, report: Progress): Recognized {
        // Подсказки выбирают декодер независимо от режима. При наличии только
        // правил написания оставляем обычный WASM, включая обработку наложений.
        val hotwords = dictionary.hotwords
        val native = if (hotwords.isNotEmpty()) NativeDictation(app, models, hotwords) else null
        try {
            // Декодер получает нормализованные слова, а склейке нужен исходный
            // регистр имён. Передаём его строкой JSON только при диктовке.
            val hints = if (dictation) ",${JSONObject.quote(dictionary.hints)}" else ""
            val command = "window.runAudio2TXT($speakers,$dictation,${native != null}$hints)"
            return execute(file, command, report, native = native, phrase = phrase) { msg ->
                val doc = msg.getJSONObject("document")
                // Замены выполняются на потоке моста один раз после сборки
                // всех фрагментов, когда уже известны границы говорящих.
                Recognized(dictionary.apply(Transcript.read(doc), diarized = speakers && !dictation), doc.getLong("duration_ms"))
            }
        } finally {
            if (native != null) withContext(NonCancellable + Dispatchers.IO) { native.close() }
        }
    }

    // Ветку подготовки можно запустить без весов распознавания. Декодер
    // выдаёт тот же моно PCM 16 кГц, что и микрофон, поэтому используем
    // имеющийся заголовок WAV. Файл закрывается до вычисления хеша.
    suspend fun extractAudio(file: File, wav: File, report: Progress) {
        wav.outputStream().use { out ->
            out.write(ByteArray(Wave.HEADER))
            execute(file, "window.extractAudio()", report, out) { Unit }
        }
        if (Wave.finalize(wav) == 0L) throw IOException("В записи нет звука.")
    }

    private suspend fun <T> execute(file: File?, script: String, report: Progress,
                                    pcm: OutputStream? = null, native: NativeDictation? = null,
                                    phrase: ByteArray? = null,
                                    readResult: (JSONObject) -> T) =
        withContext(Dispatchers.Main.immediate) {
            // The service owns this WebView, not the Activity. Rotation or
            // leaving the screen must not destroy an in-flight transcript.
            val result = CompletableDeferred<T>()
            val cleaned = CompletableDeferred<Unit>()
            var started = false
            val web = WebView(app)
            val server = EngineServer(app.assets,models,file,phrase)
            web.localOnly(object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true
                override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                    if (request.url.toString().startsWith(server.base)) return null
                    return WebResourceResponse("text/plain","utf-8",404,"Not Found",emptyMap(),ByteArrayInputStream(ByteArray(0)))
                }
                override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                    result.completeExceptionally(IOException("Android завершил обработку. Освободите память и повторите."))
                    return true
                }
                override fun onReceivedError(view: WebView, request: WebResourceRequest, error: android.webkit.WebResourceError) {
                    if (request.isForMainFrame) result.completeExceptionally(IOException("Не удалось открыть локальный движок."))
                }
            })
            web.addJavascriptInterface(object {
                @JavascriptInterface fun cleaned() { cleaned.complete(Unit) }

                @JavascriptInterface fun recognizeSpeech(samples: String): String {
                    return try {
                        check(result.isActive)
                        obj("result" to checkNotNull(native).recognize(samples)).toString()
                    } catch (_: Exception) {
                        obj("error" to "Не удалось распознать речь с подсказками.").toString()
                    }
                }

                // Invoked on the private Java bridge thread. Parse large
                // documents here, touching WebView only on the main looper.
                @JavascriptInterface fun postMessage(raw: String) {
                    if (result.isCompleted) return
                    try {
                        val msg = JSONObject(raw)
                        when (msg.getString("type")) {
                            "ready" -> android.os.Handler(app.mainLooper).post {
                                if (result.isActive) {
                                    started = true
                                    web.evaluateJavascript(script,null)
                                }
                            }
                            "progress" -> report(msg.getString("label"),msg.getInt("percent"))
                            "error" -> result.completeExceptionally(IOException(msg.getString("message")))
                            "pcm" -> checkNotNull(pcm).write(Base64.getDecoder().decode(msg.getString("chunk")))
                            "result" -> result.complete(readResult(msg))
                        }
                    } catch (e: Exception) { result.completeExceptionally(e) }
                }
            }, "AndroidEngine")
            try {
                withContext(Dispatchers.IO) { server.start() }
                web.loadUrl(server.base+"index.html")
                result.await()
            } finally {
                val cancelDiskJob = started && result.isActive && phrase == null
                result.cancel()
                try {
                    // После успешного ответа host.js уже убрал PCM. При
                    // отмене ждём подтверждения очистки, но зависший renderer
                    // не должен остановить всю очередь следующей записи.
                    if (cancelDiskJob) withContext(NonCancellable) {
                        web.evaluateJavascript("window.cancelAudio()",null)
                        kotlinx.coroutines.withTimeoutOrNull(1500L) { cleaned.await() }
                    }
                } finally {
                    web.destroy()
                    server.close()
                }
            }
        }
}
