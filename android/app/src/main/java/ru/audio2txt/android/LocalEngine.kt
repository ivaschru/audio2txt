package ru.audio2txt.android

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileInputStream
import java.io.FilterInputStream
import java.io.IOException
import java.io.InputStream
import java.io.SequenceInputStream
import java.io.OutputStream
import java.util.Base64
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import org.json.JSONObject

const val UI_ORIGIN = "https://appassets.androidplatform.net"
const val UI_PAGE = "$UI_ORIGIN/ui/index.html"
private const val ENGINE_ORIGIN = "https://engine.audio2txt.invalid"
private const val ROOT = "/audio/local-assets/"
private const val ENGINE_PAGE = ENGINE_ORIGIN + ROOT + "index.html"

/** A WebViewClient receives requests on Chromium IO threads. Serve exactly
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

/** Disjoint origins separate UI commands from inference workers. The app
 * never navigates either page to a remote URL. Returning a real 404 instead
 * of null matters: null asks WebView to fall back to the public network. */
open class PackagedClient(
    private val context: Context,
    private val audio: File? = null,
    private val models: Models? = null
) : WebViewClient() {
    private val folder = if (audio == null) "ui" else "engine"
    private val origin = if (audio == null) UI_ORIGIN else ENGINE_ORIGIN
    private val prefix = if (audio == null) "/ui/" else ROOT
    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true

    private fun missing() = WebResourceResponse("text/plain","utf-8",404,"Not Found",
        emptyMap(),ByteArrayInputStream(ByteArray(0)))

    override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse {
        val url = request.url
        val name = url.path ?: return missing()
        if (request.method != "GET" || url.scheme != "https" || url.encodedAuthority != origin.removePrefix("https://")
            || !name.startsWith(prefix) || ".." in url.pathSegments || '\\' in name) return missing()
        val key = name.removePrefix(prefix)
        return try {
            when {
                key == "recording" && audio != null -> stream(audio,request)
                key.startsWith("model/") -> models?.asset(key.removePrefix("model/"))?.let { stream(it,request) } ?: missing()
                else -> {
                    val type = when (key.substringAfterLast('.')) {
                        "js","mjs" -> "text/javascript"
                        "html" -> "text/html"
                        "css" -> "text/css"
                        "wasm" -> "application/wasm"
                        "onnx" -> "application/octet-stream"
                        "svg" -> "image/svg+xml"
                        else -> return missing()
                    }
                    val input = context.assets.open("$folder/$key")
                    // The native store is authoritative; disable only the
                    // worker's second Cache Storage copy of the large weights.
                    val bytes = if (key == "model-cache-v2.js")
                        SequenceInputStream(ByteArrayInputStream(
                            "Object.defineProperty(globalThis,'caches',{value:undefined});\n".toByteArray()),input)
                        else input
                    WebResourceResponse(type,if (type.startsWith("text/")) "UTF-8" else null,
                        200,"OK",mapOf("Cache-Control" to "no-store"),bytes)
                }
            }
        } catch (_: IOException) { missing() }
    }

    private fun stream(file: File, request: WebResourceRequest): WebResourceResponse {
        val size = file.length()
        val range = request.requestHeaders.entries.firstOrNull { it.key.equals("Range",true) }
            ?.value?.let { Regex("""bytes=(\d+)-(\d*)""").matchEntire(it) }
        val start = range?.groupValues?.get(1)?.toLongOrNull() ?: 0L
        val end = range?.groupValues?.get(2)?.toLongOrNull() ?: (size - 1)
        if (start !in 0..end || end >= size) return missing()
        val length = end - start + 1
        val headers = mutableMapOf("Content-Length" to length.toString(), "Accept-Ranges" to "bytes",
            "Cache-Control" to "no-store")
        val input = FileInputStream(file)
        if (range == null) return WebResourceResponse("application/octet-stream",null,200,"OK",headers,input)
        headers["Content-Range"] = "bytes $start-$end/$size"
        input.channel.position(start)
        return WebResourceResponse("application/octet-stream",null,206,"Partial Content",headers,WindowStream(input,length))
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
            return execute(file, command, report, native = native) { msg ->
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

    private suspend fun <T> execute(file: File, script: String, report: Progress,
                                    pcm: OutputStream? = null, native: NativeDictation? = null,
                                    readResult: (JSONObject) -> T) =
        withContext(Dispatchers.Main.immediate) {
            // The service owns this WebView, not the Activity. Rotation or
            // leaving the screen must not destroy an in-flight transcript.
            val result = CompletableDeferred<T>()
            val web = WebView(app)
            web.localOnly(object : PackagedClient(app,file,models) {
                override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                    result.completeExceptionally(IOException("Android завершил обработку. Освободите память и повторите."))
                    return true
                }
                override fun onReceivedError(view: WebView, request: WebResourceRequest, error: android.webkit.WebResourceError) {
                    if (request.isForMainFrame) result.completeExceptionally(IOException("Не удалось открыть локальный движок."))
                }
            })
            web.addJavascriptInterface(object {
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
                                if (result.isActive) web.evaluateJavascript(script,null)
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
                web.loadUrl(ENGINE_PAGE)
                result.await()
            } finally {
                result.cancel()
                web.destroy()
            }
        }
}
