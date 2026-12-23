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

    @Test fun syncUsesAccountCursorAndCommitsOnlyCompleteBatches() = runBlocking {
        val user = Account("a","test@example.invalid","test-only",Long.MAX_VALUE)
        val db = Library(temp.root).apply { load() }
        val text = Transcript(emptyMap(), listOf(Cue(0,200,null,"Тест")))
        val edited = Transcript(emptyMap(), listOf(Cue(0,200,null,"Правка")))
        val local = Recording("На телефоне",local=text,cabinet=mapOf("a" to CabinetCopy("own",1,true,edited)))
        db.add(local)
        fun entry(id: String, version: Int=1) = obj("id" to id,"version" to version,"audio" to true,
            "created" to 1700000000,"duration" to 200,"title" to id)
        fun page(next: String, entries: List<JSONObject> = emptyList(), removed: List<String> = emptyList(),
                 reset: Boolean = false, more: Boolean = false) = MockResponse().setBody(
            obj("nextCursor" to next,"hasMore" to more,"reset" to reset,
                "entries" to org.json.JSONArray(entries),"removedIds" to org.json.JSONArray(removed)).toString())
        fun document(entry: JSONObject, content: Transcript) = MockResponse().setBody(
            obj("entry" to entry,"document" to content.json()).toString())

        MockWebServer().use { server ->
            val api = Api(server.url("/").toString().trimEnd('/'))
            val path = "/api/v1/macos/library"
            server.enqueue(page("half",listOf(entry("own")),reset=true,more=true))
            server.enqueue(page("base",listOf(entry("other"))))
            server.enqueue(document(entry("other"),text))
            Sync(db,api,rawAudio).synchronize(user) { _,_ -> }
            assertEquals("$path?sync=1&cards=1",server.takeRequest().path)
            assertEquals("$path?sync=1&cards=1&cursor=half",server.takeRequest().path)
            assertEquals("$path/other?cards=1&includeOriginal=1",server.takeRequest().path)
            val restored = Library(temp.root).apply { load() }
            val copy = restored.items.single { it.owner == user.id }
            val sync = Sync(restored,api,rawAudio)
            assertEquals("base",restored.cursor("a"))
            assertNull(restored.cursor("b"))

            // Первая страница без entries не последняя. Если чтение документа
            // на второй сорвалось, не применяем и удаление с первой страницы.
            for (attempt in 1..2) {
                server.enqueue(page("mid",removed=listOf("own"),more=true))
                server.enqueue(page("done",listOf(entry("other",2))))
                server.enqueue(if (attempt==1) MockResponse().setResponseCode(500) else document(entry("other",2),edited))
                if (attempt==1) {
                    try {
                        sync.synchronize(user) { _,_ -> }
                        fail("Ожидалась ошибка документа")
                    } catch (_: CloudError) { }
                    val prior = Library(temp.root).apply { load() }
                    assertEquals("base",prior.cursor("a"))
                    assertNotNull(prior.require(local.id).cloud("a"))
                    assertEquals("base",restored.cursor("a"))
                    assertEquals(text,restored.require(copy.id).text("a"))
                } else {
                    server.enqueue(page("idle"))
                    sync.synchronize(user) { _,_ -> }
                    assertEquals("done",restored.cursor("a"))
                    assertEquals(edited,restored.require(copy.id).text("a"))
                    val detached = restored.require(local.id)
                    assertNull(detached.cloud("a"))
                    assertEquals(text,detached.local)
                    assertEquals(edited,detached.text("a",preferCloud=true))
                    assertEquals(text,detached.text("b",preferCloud=true))
                }
                assertEquals("$path?sync=1&cards=1&cursor=base",server.takeRequest().path)
                assertEquals("$path?sync=1&cards=1&cursor=mid",server.takeRequest().path)
                assertEquals("$path/other?cards=1&includeOriginal=1",server.takeRequest().path)
            }

            // Пустая дельта не разрывает связи. Сброс позиции требует
            // полного обхода и сверки даже при пустом новом снимке.
            server.enqueue(page("reset",reset=true))
            sync.synchronize(user) { _,_ -> }
            assertEquals("$path?sync=1&cards=1&cursor=done",server.takeRequest().path)
            assertNotNull(restored.require(copy.id).cloud("a"))
            sync.synchronize(user) { _,_ -> }
            assertEquals("$path?sync=1&cards=1&cursor=idle",server.takeRequest().path)
            val final = Library(temp.root).apply { load() }
            assertEquals("reset",final.cursor("a"))
            assertNull(final.require(copy.id).cloud("a"))
            assertEquals(edited,final.require(copy.id).text("a"))
            assertNull(final.require(copy.id).text("b"))
            assertEquals(11,server.requestCount)
        }
    }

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
            server.enqueue(MockResponse().setBody("""{"entries":[]}"""))
            server.enqueue(MockResponse().setBody(entry("local").put("recordedAt",1700000000.123).toString()))
            client.synchronize(user) { _,_ -> }
            assertEquals(3,server.requestCount)
            assertEquals("/api/v1/macos/library?sync=1&cards=1",server.takeRequest().path)
            assertEquals("/api/v1/macos/library?after=legacy",server.takeRequest().path)
            val patch = server.takeRequest()
            assertEquals("PATCH",patch.method)
            assertEquals("/api/v1/macos/library/local/recorded-at",patch.path)
            assertEquals("application/json",patch.getHeader("Content-Type")?.substringBefore(";"))
            assertNull(patch.getHeader("Upload-Offset"))
            assertEquals(1700000000.123,JSONObject(patch.body.readUtf8()).getDouble("recordedAt"),0.0)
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
                Sync(db,api,missing).transcribe(user,row,true) { _,_ -> }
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
            // Потеря ответа на start не должна повторить ни POST, ни извлечение звука.
            server.enqueue(MockResponse().setResponseCode(502))
            val sync = Sync(db,api,audio)
            try {
                sync.transcribe(user,row,true) { _,_ -> }
                fail("Ожидалась ошибка сети")
            } catch (e: CloudError) { assertEquals(502,e.status) }
            server.enqueue(MockResponse().setBody("""{"state":"priced","price_kopecks":0}"""))
            val restored = Library(temp.root).apply { load() }
            assertEquals("job",Sync(restored,api,audio).transcribe(user,restored.require(row.id),true) { _,_ -> })
            assertEquals(6,server.requestCount)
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

    @Test fun startAlwaysSendsTheDeviceSnapshotEvenWithEmptyPersonalRules() {
        MockWebServer().use { server ->
            val api = Api(server.url("/").toString().trimEnd('/'))
            for (enabled in listOf(true, false)) {
                server.enqueue(MockResponse().setBody("{}"))
                api.start(Account("a","test@example.invalid","test-only",Long.MAX_VALUE),
                    "job", DictationDictionary("", "", enabled))
                val request = server.takeRequest()
                assertEquals("POST", request.method)
                assertEquals("/api/v1/macos/jobs/job/start", request.path)
                val sent = JSONObject(request.body.readUtf8()).getJSONObject("dictionary")
                assertEquals("",sent.getString("hints"))
                assertEquals("",sent.getString("spelling"))
                assertEquals(enabled,sent.getBoolean("builtinsEnabled"))
            }
        }
    }

    /** Exercise the app's HTTP requests using synthetic data on an ephemeral
     * loopback port. No account or production call is needed for this test. */
    @Test fun resumedUploadStartsOnceWithOriginalDictionary() = runBlocking {
        val server = MockWebServer()
        val starts = AtomicInteger()
        val uploads = AtomicInteger()
        val offsets = CopyOnWriteArrayList<String>()
        val price = AtomicInteger(125)
        val dictionary = DictationDictionary("Фиппо\r\nFippo", "фипо = Fippo\nПроверка = повтор")
        val sent = CopyOnWriteArrayList<Pair<String, JSONObject>>()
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
                if (request.getHeader("Content-Type")?.contains("application/json") == true) {
                    val body = JSONObject(request.body.clone().readUtf8())
                    if (body.has("dictionary")) sent += route to body.getJSONObject("dictionary")
                }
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
            assertNull(client.transcribe(account,row,true,dictionary) { _,_ -> })
            assertEquals(listOf("3","8"),offsets)
            val (path, payload) = sent.single()
            assertEquals("/api/v1/macos/jobs/job/start", path)
            assertEquals("Фиппо\nFippo", payload.getString("hints"))
            assertEquals(dictionary.spelling, payload.getString("spelling"))
            assertTrue(payload.getBoolean("builtinsEnabled"))
            assertEquals(1,starts.get())
            assertEquals(1,uploads.get())
            assertEquals(doc,db.require(row.id).text("a"))
            assertTrue(db.require(row.id).jobs.isEmpty())
            assertTrue(db.audio(row)!!.exists())
        } finally { server.shutdown() }
    }
}
