package ru.audio2txt.android

import java.io.IOException
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.runBlocking
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class CloudTest {
    @get:Rule val temp = TemporaryFolder()
    private val rawAudio get() = UploadAudio(temp.root, { _,_,_ -> error("Обычное аудио") }, { true })

    @Test fun recordedAtSurvivesLegacySyncAndUnchangedTextVersion() = runBlocking {
        val user = Account("a","test@example.invalid","test-only",Long.MAX_VALUE)
        val db = Library(temp.root).apply { load() }
        val text = Transcript(emptyMap(), listOf(Cue(0,200,null,"Тест")))
        fun row(job: String, owner: String? = null) = Recording(job, created=1700000000123, owner=owner, local=text,
            cabinet=mapOf("a" to CabinetCopy(job,1,true,text)))
        val local = row("local")
        val copy = row("copy","a").copy(file="cabinet-test.mp3")
        val other = row("other","a")
        val legacy = row("legacy")
        listOf(local,copy,other,legacy).forEach(db::add)
        fun entry(job: String) = obj("id" to job,"version" to 1,"audio" to true)
        val entries = listOf(
            entry("local").put("needsRecordedAt",true),
            entry("copy").put("needsRecordedAt",true),
            entry("other").put("recordedAt",1600000000.789),
            entry("legacy"))
        MockWebServer().use { server ->
            val api = Api(server.url("/").toString().trimEnd('/'))
            val client = Sync(db,api,rawAudio)
            server.enqueue(MockResponse().setBody(obj("entries" to org.json.JSONArray(entries)).toString()))
            server.enqueue(MockResponse().setBody(entry("local").put("recordedAt",1700000000.123).toString()))
            server.enqueue(MockResponse().setBody("""{"entries":[]}"""))
            client.synchronize(user) { _,_ -> }
            assertEquals(3,server.requestCount)
            assertEquals("GET",server.takeRequest().method)
            val patch = server.takeRequest()
            assertEquals("PATCH",patch.method)
            assertEquals("/api/v1/macos/library/local/recorded-at",patch.path)
            assertEquals("application/json",patch.getHeader("Content-Type")?.substringBefore(";"))
            assertNull(patch.getHeader("Upload-Offset"))
            assertEquals(1700000000.123,JSONObject(patch.body.readUtf8()).getDouble("recordedAt"),0.0)
            assertEquals("GET",server.takeRequest().method)
            val restored = Library(temp.root).apply { load() }
            assertEquals(local,restored.require(local.id))
            assertEquals(copy,restored.require(copy.id))
            assertEquals(1600000000789,restored.require(other.id).created)
            assertEquals(text,restored.require(other.id).local)
            assertEquals(legacy,restored.require(legacy.id))

            // У скачанной копии с прежнего сервера неизвестна дата создания,
            // даже если пользователь уже расшифровал её на телефоне.
            for (record in listOf(local,copy,other)) {
                server.enqueue(MockResponse().setBody("""{"id":"job"}"""))
                api.put(user,restored.require(record.id))
                val put = server.takeRequest()
                assertEquals("PUT",put.method)
                val data = JSONObject(put.body.readUtf8())
                when (record) {
                    copy -> assertFalse(data.has("recordedAt"))
                    other -> assertEquals(1600000000.789,data.getDouble("recordedAt"),0.0)
                    else -> assertEquals(1700000000.123,data.getDouble("recordedAt"),0.0)
                }
            }
        }
    }

    @Test fun preparesOnlyAudioBeforeAnyUploadAndRemovesScratch() = runBlocking {
        val user = Account("a","test@example.invalid","test-only",Long.MAX_VALUE)
        val db = Library(temp.root).apply { load() }
        val row = Recording("Видео",file="original.mp4",created=1700000000123)
        db.add(row)
        db.folder(row.id).mkdirs()
        val source = db.audio(row)!!.apply { writeText("original video") }
        val cache = temp.newFolder()
        MockWebServer().use { server ->
            val api = Api(server.url("/").toString().trimEnd('/'))
            val missing = UploadAudio(cache, { _,dest,_ ->
                dest.writeText("partial")
                throw IOException("Нет звука")
            }, { false })
            try {
                Sync(db,api,missing).transcribe(user,row,true,null) { _,_ -> }
                fail("Ожидалась ошибка извлечения")
            } catch (e: IOException) { assertEquals("Нет звука",e.message) }
            assertEquals(0,server.requestCount)
            assertTrue(cache.list()!!.isEmpty())
            val extracted = ByteArray(51) { it.toByte() }
            val audio = UploadAudio(cache, { file,dest,_ ->
                assertEquals(source,file)
                assertEquals(0,server.requestCount)
                dest.writeBytes(extracted)
            }, { false })
            server.enqueue(MockResponse().setBody("""{"uploadId":"pending","offset":0,"chunkSize":100}"""))
            server.enqueue(MockResponse().setBody("""{"offset":51}"""))
            server.enqueue(MockResponse().setBody("""{"jobId":"job"}"""))
            server.enqueue(MockResponse().setBody("""{"state":"priced","priceKopecks":125}"""))
            val quote = Sync(db,api,audio).transcribe(user,row,true,null) { _,_ -> }
            assertEquals(Price(row.id,"a","job",125),quote)
            val upload = JSONObject(server.takeRequest().body.readUtf8())
            assertEquals("Видео.wav",upload.getString("name"))
            assertEquals(extracted.size,upload.getInt("size"))
            assertEquals(1700000000.123,upload.getDouble("recordedAt"),0.0)
            assertArrayEquals(extracted,server.takeRequest().body.readByteArray())
            assertEquals("original video",source.readText())
            assertTrue(cache.list()!!.isEmpty())
        }
    }

    @Test fun loginAttemptIsBoundToOneCallback() {
        val first = Login.pending()
        val second = Login.pending()
        val url = Login.browser(first).toHttpUrl()
        assertTrue(Login.matches(first,CALLBACK,url.queryParameter("state")))
        assertFalse(Login.matches(second,CALLBACK,url.queryParameter("state")))
        assertFalse(Login.matches(first,CALLBACK+"/more",url.queryParameter("state")))
        assertFalse(url.toString().contains(first.getString("verifier")))
        assertEquals("S256",url.queryParameter("code_challenge_method"))
        assertEquals(CLIENT_ID,url.queryParameter("client_id"))
        assertEquals(CALLBACK,url.queryParameter("redirect_uri"))
        assertEquals(43,url.queryParameter("code_challenge")!!.length)
    }

    /** Exercise the app's HTTP requests using synthetic data on an ephemeral
     * loopback port. No account or production call is needed for this test. */
    @Test fun resumedUploadAndPriceChanges() = runBlocking {
        val server = MockWebServer()
        val starts = AtomicInteger()
        val uploads = AtomicInteger()
        val offsets = CopyOnWriteArrayList<String>()
        val price = AtomicInteger(125)
        val doc = Transcript(mapOf(),listOf(Cue(0,1000,null,"Проверка")))
        val db = Library(temp.root).apply { load() }
        val row = Recording("Тест",file="demo.wav",duration=1000)
        db.add(row)
        db.folder(row.id).mkdirs()
        db.audio(row)!!.writeBytes(ByteArray(13))
        val account = Account("a","test@example.invalid","test-only",Long.MAX_VALUE)
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val route = request.requestUrl?.encodedPath.orEmpty()
                var status = 200
                val result = when {
                    request.getHeader("Authorization") != "Bearer test-only" -> { status=401; obj() }
                    route == "/api/v1/uploads" -> {
                        uploads.incrementAndGet()
                        obj("uploadId" to "pending","offset" to 3,"chunkSize" to 5)
                    }
                    route.endsWith("/pending") -> {
                        val offset = request.getHeader("Upload-Offset")
                        offsets.add(offset)
                        if (offset == "3") { status=409; obj("offset" to 8) } else obj("offset" to 13)
                    }
                    route.endsWith("/finish") -> obj("jobId" to "job")
                    route.endsWith("/start") -> { starts.incrementAndGet(); obj("ok" to true) }
                    route == "/api/v1/jobs/job" -> if (starts.get()==0)
                        obj("state" to "priced","priceKopecks" to price.get()) else obj("state" to "done")
                    route.endsWith("/library/job") -> obj("entry" to obj("id" to "job","title" to row.title,
                        "version" to 1,"created" to 1,"duration" to 1000,"audio" to true),"document" to doc.json())
                    else -> { status=404; obj() }
                }
                return MockResponse().setResponseCode(status).setBody(result.toString())
            }
        }
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val api = Api(server.url("/").toString().trimEnd('/'))
            val client = Sync(db,api,rawAudio)
            val initial = client.transcribe(account,row,true,null) { _,_ -> }
            assertEquals(Price(row.id,"a","job",125),initial)
            assertEquals(listOf("3","8"),offsets)
            assertEquals(0,starts.get())
            val stored = Library(temp.root).apply { load() }.require(row.id)
            assertEquals("job",stored.jobs["a"])
            price.set(150)
            val revised = client.transcribe(account,stored,true,initial) { _,_ -> }
            assertEquals(150L,revised!!.kopecks)
            assertEquals(0,starts.get())
            assertNull(client.transcribe(account,stored,true,revised) { _,_ -> })
            assertEquals(1,starts.get())
            assertEquals(1,uploads.get())
            assertEquals(doc,db.require(row.id).text("a"))
            assertTrue(db.require(row.id).jobs.isEmpty())
            assertTrue(db.audio(row)!!.exists())
        } finally { server.shutdown() }
    }
}
