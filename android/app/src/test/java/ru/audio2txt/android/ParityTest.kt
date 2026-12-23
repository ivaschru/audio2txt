package ru.audio2txt.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.Rule
import org.junit.rules.TemporaryFolder
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer

class ParityTest {
    @get:Rule val temp = TemporaryFolder()
    private val source = Transcript(mapOf("x" to "Анна"), listOf(
        Cue(0,1000,"x","Да."),Cue(1000,2000,"x","Хорошо.")))
    private fun Transcript.words(vararg words: String) = copy(cues=cues.mapIndexed { i,cue -> cue.copy(text=words[i]) })
    private val row = Recording("Встреча",local=source,duration=2000)
    private fun edit(doc: Transcript) = obj("mode" to "edit","document" to doc.json())

    @Test fun manualBoundariesAndHistorySurviveRestartAndRerun() {
        val db = Library(temp.root).apply { load(); add(row) }
        val text = source.words("Первая","вторая")
        val edited = db.change(row.id) { EditSession(it,null,false).apply(it,edit(text)) }
        assertEquals(text,edited.readingText(null))
        val retry = Recognized(source.words("Новая","попытка."),2000)
        db.change(row.id) { it.recognized(null,retry) }
        val live = Library(temp.root).apply { load() }.require(row.id)
        assertEquals(text,live.readingText(null))
        assertEquals(source,live.history(null).original)
        val accepted = EditSession(live,null,false).apply(live,obj("mode" to "preview"))
        assertEquals(retry.document.paragraphs(),accepted.local)
        assertNull(accepted.history(null).preview)
        val restored = EditSession(accepted,null,false).apply(accepted,obj("mode" to "previous"))
        assertEquals(text,restored.readingText(null))
        assertEquals(source,restored.startSync("a").initial?.text)
        assertEquals(source,EditSession(restored,null,false).apply(restored,obj("mode" to "original")).local)
        assertThrows(IllegalStateException::class.java) { EditSession(live,null,false).apply(accepted,edit(text)) }
    }

    @Test fun independentChangesAndStructuralAmbiguity() {
        val local = source.words("Моё","Хорошо.")
        val remote = source.words("Да.","Другое")
        val merged = mergeEdits(source,local,remote)!!
        assertEquals(source.words("Моё","Другое"),merged.text)
        assertEquals(emptyList<Int>(),merged.disputed)
        assertNull(mergeEdits(source,local,remote.copy(cues=remote.cues.drop(1))))
        assertNull(mergeEdits(source,local,remote.copy(cues=remote.cues.map { it.copy(start=0) })))
        val ambiguous = source.copy(cues=List(2) { source.cues[0] })
        assertNull(mergeEdits(ambiguous,ambiguous.words("Л","2"),ambiguous.words("П","2")))
    }

    @Test fun conflictKeepsBothVariantsAndQueuesOnlyExplicitSelection() = runBlocking {
        val initial = row.copy(cabinet=mapOf("a" to CabinetCopy("job",1,false,source,title=row.title)))
        val edited = EditSession(initial,"a",false).apply(initial,edit(source.words("Л1","Л2")))
        val db = Library(temp.root).apply { load(); add(edited) }
        val remote = source.words("П1","П2")
        MockWebServer().use { server ->
            val entry = obj("id" to "job","title" to row.title,"version" to 2,"documentVersion" to 2,
                "audio" to false,"duration" to 2000,"created" to 10)
            server.enqueue(MockResponse().setResponseCode(409).setBody("{}"))
            server.enqueue(MockResponse().setBody(obj("entry" to entry,"document" to remote.json()).toString()))
            server.enqueue(MockResponse().setBody(obj("entries" to JSONArray(listOf(entry)),
                "reset" to false,"nextCursor" to "new","hasMore" to false,"removedIds" to JSONArray()).toString()))
            val sync = Sync(db,Api(server.url("/").toString().trimEnd('/')),
                UploadAudio(temp.root,{ _,_,_ -> error("Без звука") }, { true }))
            sync.synchronize(Account("a","test@example.invalid","test",Long.MAX_VALUE)) { _,_ -> }
            assertEquals(3,server.requestCount)
        }
        val live=Library(temp.root).apply { load() }.require(row.id)
        assertEquals(listOf(0,1),live.history("a").disputed)
        assertTrue(live.cloud("a")!!.pending.isEmpty())
        val result=EditSession(live,"a",false).apply(live,obj("mode" to "conflict","selected" to JSONArray(listOf(1))))
        assertEquals(source.words("Л1","П2"),result.local)
        assertEquals(setOf("document"),result.cloud("a")!!.pending)
        assertTrue(result.cloud("a")!!.conflicts.isEmpty())
        assertNull(Recording.read(JSONObject(result.json().toString())).history("b").original)
    }

    @Test fun localQueueCancelsByAttemptAndAdvancesOnAnyCompletion() {
        val queue = ProcessingQueue()
        fun ticket(id: String) = Ticket(Work("Старт",id),true,false,null) {}
        val first=ticket("1")
        val middle=ticket("2")
        val last=ticket("3")
        listOf(first,middle,last).forEach { assertTrue(queue.start(it)) }
        assertFalse(queue.start(ticket("3")))
        assertNull(queue[last.id])
        assertEquals(setOf("1","2","3"),queue.rows)
        assertTrue(queue.cancelWaiting(middle.id))
        assertEquals("В очереди · 1",queue.localProgress().getValue("3").getString("label"))
        assertSame(last,queue.finish(first))
        assertFalse(queue.cancelWaiting(last.id))
        assertNull(queue.finish(first))
        assertSame(last,queue.exclusive)
        assertTrue(queue.start(ticket("1")))
        assertEquals("1",queue.finish(last)!!.work.row)
        queue.finish(queue.exclusive!!)
        assertFalse(queue.busy)
    }

    @Test fun progressIsMonotonicAndCompletionRequiresSave() {
        var time=0L
        val seen=mutableListOf<Int>()
        val clock=LocalProgress(true,1000,2f,{ _,value -> seen.add(value) }) { time }
        time=1000
        clock.progress("Речь",25)
        clock.progress("Речь",14)
        time=3000
        clock.progress("Речь",100)
        assertEquals(listOf(30,30,99),seen)
        assertEquals(2.25f,clock.finish(1000))
        assertEquals(100,seen.last())
    }

    @Test fun cardsExchangeMetadataAndLaterAcquireTheirFirstText() = runBlocking {
        val user = Account("a","test@example.invalid","test-only",Long.MAX_VALUE)
        val local = Recording("На телефоне",file="original.wav",duration=2000)
        val db = Library(temp.root).apply {
            load()
            add(local)
            audio(local)!!.apply { parentFile!!.mkdirs(); writeText("Этот файл не передаётся") }
        }
        fun card(id: String, title: String, source: String) = obj("id" to id,"title" to title,
            "created" to 10,"version" to 0,"duration" to 2000,"audio" to false,
            "hasTranscript" to false,"recordingSource" to source,"documentVersion" to 0)
        fun page(cursor: String,vararg cards: JSONObject) = obj("nextCursor" to cursor,"reset" to false,
            "entries" to JSONArray(cards.toList()),"removedIds" to JSONArray(),"hasMore" to false,
            "supportsRecordingCards" to true)
        val first = card("one",local.title,"Android").put("localId",local.id)
        val other = card("two","В машине","iOS")
        MockWebServer().use { server ->
            fun reply(json: JSONObject) = server.enqueue(MockResponse().setBody(json.toString()))
            val sync = Sync(db,Api(server.url("/").toString().trimEnd('/')),
                UploadAudio(temp.root,{ _,_,_ -> error("Без звука") }, { true }))
            reply(page("1",other))
            reply(first)
            sync.synchronize(user) { _,_ -> }
            assertEquals(2,server.requestCount)
            assertEquals("/api/v1/macos/library?sync=1&cards=1",server.takeRequest().path)
            val send = server.takeRequest()
            assertEquals("/api/v1/macos/recordings/"+local.id,send.path)
            val fields = JSONObject(send.body.readUtf8())
            assertEquals("Android",fields.getString("sourceClient"))
            assertFalse(fields.has("document") || fields.has("audio"))
            val copy = Library(temp.root).apply { load() }.items.first { it.owner == user.id }
            assertNull(copy.text(user.id))
            assertEquals("iOS",copy.view(user.id,false).getString("sourceClient"))
            assertFalse(copy.visible("b"))
            db.change(local.id) { it.recognized(user.id,Recognized(source,2000)) }
            reply(page("2"))
            reply(obj("id" to "one"))
            reply(obj("entry" to first.put("hasTranscript",true).put("version",1),"document" to source.json()))
            sync.synchronize(user) { _,_ -> }
            assertEquals(5,server.requestCount)
            server.takeRequest()
            assertEquals("/api/v1/macos/library/"+local.id,server.takeRequest().path)
            assertEquals(source,db.require(local.id).cloud("a")!!.text)
            assertEquals(2,db.items.size)
        }
    }

    @Test fun linkConflictNeverPaysOrUploadsAgain() = runBlocking {
        val user = Account("a","test@example.invalid","test-only",Long.MAX_VALUE)
        val link = CabinetCopy("card",1,false,source)
        val pending = row.copy(cabinet=mapOf("a" to link),jobs=mapOf("a" to "work"))
        val db = Library(temp.root).apply { load(); add(pending) }
        MockWebServer().use { server ->
            val api = Api(server.url("/").toString().trimEnd('/'))
            val sync = Sync(db,api,UploadAudio(temp.root,{ _,_,_ -> error("Без звука") }, { true }))
            fun price() = server.enqueue(MockResponse().setBody("""{"state":"priced","priceKopecks":100}"""))
            price()
            server.enqueue(MockResponse().setResponseCode(409).setBody("{}"))
            price()
            try {
                sync.transcribe(user,pending,true,resume="work") { _,_ -> }
                fail("Ожидался конфликт привязки")
            } catch (e: CloudError) { assertEquals(409,e.status) }
            val live = db.require(row.id)
            assertTrue(live.cloudStarts.isEmpty())
            assertEquals("work",sync.transcribe(user,live,true) { _,_ -> })
            assertEquals("GET",server.takeRequest().method)
            val post = server.takeRequest()
            assertEquals("/api/v1/macos/library/card/processing",post.path)
            val linkData = JSONObject(post.body.readUtf8())
            assertEquals("work",linkData.getString("jobId"))
            assertTrue(linkData.getBoolean("preview"))
            assertEquals("GET",server.takeRequest().method)
            assertEquals(3,server.requestCount)
        }
    }

    @Test fun passwordVariationsDisableDictation() {
        assertTrue(passwordField(0x81))
        assertTrue(passwordField(0x91))
        assertTrue(passwordField(0xe1))
        assertTrue(passwordField(0x12))
        assertFalse(passwordField(0x20001))
    }
}
