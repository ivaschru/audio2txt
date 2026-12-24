package ru.audio2txt.android

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.withTimeout
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.SocketPolicy
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class ProcessingQueueTest {
    @get:Rule val temp = TemporaryFolder()

    private fun ticket(row: String?, account: String? = "a") =
        Ticket(Work("Проверка задания",row),false,false,account) {}

    @Test fun progressUsesBytesUntilVerification() {
        val current = modelDownloadProgress(235_000_000,500_000_000)
        assertEquals(47,current.percent)
        assertEquals("Загрузка моделей · 235 из 500 МБ", current.label)
        assertEquals(99,modelDownloadProgress(623,623).percent)
        assertEquals("Загрузка моделей · 623 из 623 Б",modelDownloadProgress(623,623).label)
    }

    @Test fun cancelStalledModelAndRetry() = runBlocking {
        val work = Work("Загрузка моделей",modelDownload=true).copy(percent=47)
        assertEquals("Отменить загрузку",work.json("test").getString("cancelLabel"))
        assertEquals("Остановить",Work("Синхронизация").cancelLabel)
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
            server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
            server.start()
            val client = OkHttpClient()
            val root = temp.newFolder()
            val models = Models(root, Call.Factory { request ->
                client.newCall(request.newBuilder().url(server.url("/weight")).build())
            })
            val partial = root.resolve("gigaam-weight-only-27/encoder.int8.onnx.part")
            partial.parentFile!!.mkdirs()
            partial.writeText("abc")
            repeat(2) {
                val job = async(Dispatchers.IO) {
                    models.download(false) { _, percent -> assertTrue(percent < 100) }
                }
                val request = server.takeRequest(5,TimeUnit.SECONDS)
                withTimeout(5_000) { job.cancelAndJoin() }
                assertEquals("bytes=3-",request?.getHeader("Range"))
                assertEquals("abc",partial.readText())
                assertFalse(models.ready(false))
            }
            assertEquals(2,server.requestCount)
        }
    }

    @Test fun speechAloneNeverRequestsEditor() = runBlocking {
        // Разреженные файлы имитируют готовый комплект прежней установки.
        // Подставляем только сетевой ответ и проверяем отбор файлов и отмену.
        val root = temp.newFolder()
        val giga = root.resolve("gigaam-weight-only-27").apply { mkdirs() }
        for ((file, size) in mapOf("encoder.int8.onnx" to 240022933L, "decoder.onnx" to 4600192L,
                                   "joiner.onnx" to 2712926L, "tokens.txt" to 9982L)) {
            java.io.RandomAccessFile(giga.resolve(file), "rw").use { it.setLength(size) }
        }
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
            server.start()
            val client = OkHttpClient()
            val models = Models(root, Call.Factory { request ->
                client.newCall(request.newBuilder().url(server.url(request.url.encodedPath)).build())
            })
            models.download(false) { _, _ -> }
            assertEquals(0,server.requestCount)
            val job = async(Dispatchers.IO) { models.download(false,true) { _, _ -> } }
            val request = server.takeRequest(5,TimeUnit.SECONDS)
            withTimeout(5_000) { job.cancelAndJoin() }
            assertEquals("/ivaschru/audio2txt/releases/download/dictation-editor-v11/editor-v11.onnx",request?.path)
            assertTrue(models.ready(false))
            assertNull(models.editorFile)
        }
    }

    @Test fun separateProgressCancellationAndRetry() {
        val queue = ProcessingQueue()
        val first = ticket("one")
        val second = ticket("two")
        assertTrue(queue.start(first))
        assertFalse(queue.start(ticket("one")))
        assertTrue(queue.start(second))
        first.work = Work("Загрузка","one",42)
        val progress = queue.cloudProgress("a")
        assertEquals(42,progress.getValue("one").getInt("percent"))
        assertEquals(second.id,progress.getValue("two").getString("ticket"))
        assertTrue(queue.cloudProgress("b").isEmpty())
        assertFalse(queue.start(ticket(null,null)))
        queue.finish(first)
        val retry = ticket("one")
        assertTrue(queue.start(retry))
        queue.finish(first)
        assertNull(queue[first.id])
        assertSame(retry,queue[retry.id])
        assertSame(second,queue[second.id])
        queue.finish(second)
        queue.finish(retry)
        assertFalse(queue.busy)
        assertTrue(queue.start(ticket(null,null)))
        assertFalse(queue.start(ticket("one")))
    }

    // Два ответа приходят в обратном порядке. После запуска сервер
    // ещё раз отдаёт priced. Обрабатываем повтор как GET без второго POST.
    @Test fun twoUploadsCanFinishInReverseOrderAndResumeWithoutStartingAgain() = runBlocking {
        val db = Library(temp.root).apply { load() }
        val account = Account("a","test@example.invalid","test-only",Long.MAX_VALUE)
        fun recording(name: String) = Recording(name,file="demo.wav").also { row ->
            db.add(row)
            db.folder(row.id).mkdirs()
            db.audio(row)!!.writeBytes(name.toByteArray())
        }
        val first = recording("one")
        val second = recording("two")
        val waiting = CountDownLatch(1)
        val release = CountDownLatch(1)
        MockWebServer().use { server ->
            val starts = java.util.concurrent.CopyOnWriteArrayList<String>()
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    val route = request.path.orEmpty()
                    val data = when (route) {
                        "/api/v1/uploads" -> {
                            val name = JSONObject(request.body.readUtf8()).getString("name").substringBefore('.')
                            obj("uploadId" to name,"offset" to 0,"chunkSize" to 8)
                        }
                        "/api/v1/uploads/one", "/api/v1/uploads/two" -> {
                            if (request.body.readUtf8() != route.substringAfterLast('/'))
                                return MockResponse().setResponseCode(400)
                            obj("offset" to 3)
                        }
                        "/api/v1/uploads/one/finish" -> obj("jobId" to "one")
                        "/api/v1/uploads/two/finish" -> obj("jobId" to "two")
                        "/api/v1/macos/jobs/one/start", "/api/v1/macos/jobs/two/start" -> {
                            starts += route.split("/")[5]
                            obj("ok" to true)
                        }
                        "/api/v1/jobs/one" -> {
                            waiting.countDown()
                            release.await(10,TimeUnit.SECONDS)
                            obj("state" to "priced","priceKopecks" to 125)
                        }
                        "/api/v1/jobs/two" -> obj("state" to "priced","priceKopecks" to 456)
                        else -> return MockResponse().setResponseCode(404)
                    }
                    return MockResponse().setBody(data.toString())
                }
            }
            val api = Api(server.url("/").toString().trimEnd('/'))
            val sync = Sync(db,api,UploadAudio(temp.root,{ _,_,_ -> error("Не видео") },{ true }))
            suspend fun process(row: Recording) = sync.transcribe(account,row,true) { _,_ -> }
            val slow = async(Dispatchers.IO) { process(first) }
            try {
                assertTrue(waiting.await(5,TimeUnit.SECONDS))
                assertEquals("two",process(second))
                assertFalse(slow.isCompleted)
            } finally { release.countDown() }
            assertEquals("one",slow.await())
            assertEquals(listOf("two","one"),starts)
            assertEquals(12,server.requestCount)
            repeat(12) { server.takeRequest() }
            val restored = Library(temp.root).apply { load() }
            assertEquals("one",process(restored.require(first.id)))
            assertEquals("two",process(restored.require(second.id)))
            assertEquals(14,server.requestCount)
            repeat(2) { assertEquals("GET",server.takeRequest().method) }
        }
    }
}
