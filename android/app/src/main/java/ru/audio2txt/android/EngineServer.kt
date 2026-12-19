package ru.audio2txt.android

import android.content.res.AssetManager
import java.io.ByteArrayInputStream
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import okio.buffer
import okio.source

/** Android WebView перехватывает создание Worker, но в WebView 124
 * import и fetch внутри него идут напрямую. Как на iPhone, даём каждому
 * запуску отдельный origin на loopback. Угадывание порта не открывает
 * доступ к файлу: случайный путь живёт ровно до уничтожения WebView.
 * Ни общий каталог, ни HTTP-прокси, ни сеанс кабинета сюда не передаются. */
internal class EngineServer(private val assets: AssetManager, private val models: Models,
                            private val audio: File?, private val phrase: ByteArray?) : Closeable {
    private val listener = ServerSocket()
    private val scope = CoroutineScope(SupervisorJob()+Dispatchers.IO)
    private val connections = ConcurrentHashMap.newKeySet<Socket>()
    private val root = "/"+UUID.randomUUID()+"/audio/local-assets/"
    private val authority get() = "127.0.0.1:"+listener.localPort
    val base get() = "http://"+authority+root

    fun start() {
        listener.bind(InetSocketAddress(InetAddress.getByName("127.0.0.1"),0))
        scope.launch {
            while (!listener.isClosed) {
                val peer = try { listener.accept() } catch (_: IOException) { break }
                connections.add(peer)
                if (listener.isClosed) { peer.close(); break }
                launch {
                    try {
                        peer.use { serve(it) }
                    } catch (_: IOException) {
                        // Отмена fetch закрывает сокет даже посреди выдачи весов.
                    } finally { connections.remove(peer) }
                }
            }
        }
    }

    override fun close() {
        listener.close()
        connections.forEach { runCatching { it.close() } }
        scope.cancel()
    }

    private fun serve(peer: Socket) {
        peer.soTimeout=5000
        // Доступ к loopback есть и у других процессов. Читаем заголовки
        // построчно с границей для HTTP, не буферизуя произвольный поток.
        val reader = peer.source().buffer()
        val out = peer.getOutputStream().buffered()
        fun fail(status: String) {
            out.write("HTTP/1.1 $status\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".toByteArray())
            out.flush()
        }
        // Нужны только относительные GET. Не декодируем пути от клиента
        // и не собираем из них локальные имена вне каталога assets/engine.
        val request = reader.readUtf8LineStrict(8192).split(' ')
        val path = request.getOrNull(1)?.substringBefore('?') ?: return
        if (request.first() != "GET" || !path.startsWith(root)) return fail("404 Not Found")
        val key = path.removePrefix(root)
        if (!key.matches(Regex("[a-zA-Z0-9_./-]+")) || ".." in key) return fail("404 Not Found")
        var host: String? = null
        var range: String? = null
        while (true) {
            val line = reader.readUtf8LineStrict(8192)
            if (line.isEmpty()) break
            when (line.substringBefore(':').lowercase()) {
                "host" -> host=line.substringAfter(':').trim()
                "range" -> range=line.substringAfter(':').trim()
            }
        }
        if (host != authority) return fail("404 Not Found")
        val file = when {
            key == "recording" -> audio
            key.startsWith("model/") -> models.asset(key.removePrefix("model/")) ?: return fail("404 Not Found")
            else -> null
        }
        if (file != null) {
            val size = file.length()
            val bounds = range?.let { Regex("bytes=([0-9]+)-([0-9]*)").matchEntire(it)?.groupValues }
            val start = bounds?.get(1)?.toLongOrNull() ?: 0L
            val end = bounds?.get(2)?.toLongOrNull() ?: (size-1)
            if ((range != null && bounds == null) || start !in 0..end || end >= size)
                return fail("416 Range Not Satisfiable")
            file.inputStream().use { input ->
                input.channel.position(start)
                val count=end-start+1
                val window=if (range == null) null else "bytes $start-$end/$size"
                send(out,"application/octet-stream",WindowStream(input,count),count,window)
            }
            return
        }
        if (key == "recording" && phrase != null)
            return send(out,"application/octet-stream",ByteArrayInputStream(phrase),phrase.size.toLong())

        val type = when (key.substringAfterLast('.')) {
            "js","mjs" -> "text/javascript"
            "html" -> "text/html"
            "wasm" -> "application/wasm"
            "onnx" -> "application/octet-stream"
            else -> return fail("404 Not Found")
        }
        val stream = try { assets.open("engine/$key") } catch (_: IOException) { return fail("404 Not Found") }
        stream.use {
            // Относительные импорты сохраняют префикс автоматически.
            // Абсолютные пути общего движка привязываем к текущему заданию.
            if (key in setOf("host.js","model-cache-v2.js","diarizer/worker-pcm-v3.js")) {
                val prefix=if (key=="model-cache-v2.js") "Object.defineProperty(globalThis,'caches',{value:undefined});\n" else ""
                val bytes=(prefix+it.bufferedReader().readText().replace("/audio/local-assets/",root)).toByteArray()
                send(out,type,bytes.inputStream(),bytes.size.toLong())
            } else send(out,type,it,it.available().toLong())
        }
    }

    private fun send(out: OutputStream, type: String, data: InputStream, size: Long, range: String? = null) {
        val status=if (range==null) "200 OK" else "206 Partial Content"
        val headers=buildString {
            append("HTTP/1.1 $status\r\nContent-Type: $type\r\nContent-Length: $size\r\n")
            if (range!=null) append("Content-Range: $range\r\n")
            append("Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n")
            append("Cross-Origin-Resource-Policy: same-origin\r\nConnection: close\r\n\r\n")
        }
        out.write(headers.toByteArray())
        data.copyTo(out,65536)
        out.flush()
    }
}
