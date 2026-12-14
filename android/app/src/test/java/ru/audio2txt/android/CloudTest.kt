package ru.audio2txt.android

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
            val client = Sync(db,api)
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
