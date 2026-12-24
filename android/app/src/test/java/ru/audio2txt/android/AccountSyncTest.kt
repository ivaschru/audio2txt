package ru.audio2txt.android

import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Только синтетическая библиотека и ответы локального кабинета.
 * Вызов декодера означал бы ошибочную отправку аудио при синхронизации. */
class AccountSyncTest {
    @get:Rule val temp = TemporaryFolder()
    private val user = Account("a","test@example.invalid","test-only",Long.MAX_VALUE)
    private val doc = Transcript(mapOf("a" to "Анна"), listOf(
        Cue(0,100,"a","Два"), Cue(100,200,"a","слова.")))
    private val rawAudio get() = UploadAudio(temp.root, { _,_,_ -> error("Нет отправки аудио") }, { true })
    private fun MockWebServer.api() = Api(url("/").toString().trimEnd('/'))
    private fun MockWebServer.reply(data: JSONObject,code: Int = 200) =
        enqueue(MockResponse().setResponseCode(code).setBody(data.toString()))
    private fun entry(version: Int,title: String="Тест",trash: Double?=null,documentVersion: Int=0) =
        obj("id" to "job","title" to title,"created" to 1700000000,"duration" to 200,"version" to version,
            "documentVersion" to documentVersion,"audio" to false,"trashedAt" to trash)
    private fun page(cursor: String,vararg entries: JSONObject) =
        obj("entries" to JSONArray(entries.toList()),"removedIds" to JSONArray(),"hasMore" to false,
            "reset" to false,"nextCursor" to cursor)
    private fun MockWebServer.patch(): JSONObject {
        val request = takeRequest()
        assertEquals("PATCH",request.method)
        assertEquals("/api/v1/macos/library/job",request.path)
        return JSONObject(request.body.readUtf8())
    }

    @Test fun firstPullThenRenameTrashAndRestoreAcrossRestart() = runBlocking {
        val db = Library(temp.root).apply { load() }
        MockWebServer().use { server ->
            val initial = entry(0)
            server.reply(page("1",initial))
            server.reply(obj("entry" to initial,"document" to doc.json()))
            val client = Sync(db,server.api(),rawAudio)
            client.synchronize(user) { _,_ -> }
            assertEquals("GET",server.takeRequest().method)
            assertEquals("GET",server.takeRequest().method)
            val id = db.items.single().id
            val deleted = 1700000000123L
            db.change(id) { it.copy(title="Новое").mark(user.id,"title").withTrashDate(user.id,deleted) }
            db.maintenance(7,emptySet(),deleted+Library.DAY*8)
            val restored = Library(temp.root).apply { load() }
            val sync = Sync(restored,server.api(),rawAudio)
            val trash = entry(1,"Новое",deleted/1000.0)
            server.reply(trash)
            server.reply(page("2",trash))
            sync.synchronize(user) { _,_ -> }
            val sent = server.patch()
            assertEquals(3,sent.length())
            assertEquals(0,sent.getInt("version"))
            assertEquals("Новое",sent.getString("title"))
            assertEquals(deleted/1000.0,sent.getDouble("trashedAt"),0.0)
            assertEquals("GET",server.takeRequest().method)
            assertEquals(deleted,restored.require(id).deleted)
            assertFalse(restored.require(id).hasPendingTrash)
            // Перенос в корзину и переименование не меняют разбиение.
            assertEquals(1,restored.require(id).readingText(user.id)!!.cues.size)
            restored.change(id) { it.withTrashDate(user.id,null) }
            server.reply(entry(2,"Новое"))
            server.reply(page("3"))
            sync.synchronize(user) { _,_ -> }
            val undo = server.patch()
            assertTrue(undo.has("trashedAt") && undo.isNull("trashedAt"))
            assertEquals(1,undo.getInt("version"))
            assertNull(restored.require(id).deleted)
            val elsewhere = entry(3,"С другого устройства",deleted/1000.0)
            server.reply(page("4",elsewhere))
            server.reply(obj("entry" to elsewhere,"document" to doc.json()))
            sync.synchronize(user) { _,_ -> }
            assertEquals(deleted,restored.require(id).deleted)
            assertEquals("С другого устройства",restored.require(id).title)
        }
    }

    @Test fun concurrentChangesKeepBothAndRebaseUnrelatedFields() = runBlocking {
        val db = Library(temp.root).apply { load() }
        val row = Recording("Тест",local=doc,cabinet=mapOf("a" to CabinetCopy("job",0,false,doc,title="Тест")))
        db.add(row)
        val local = Transcript(emptyMap(),listOf(Cue(0,200,null,"На устройстве")))
        val remote = Transcript(emptyMap(),listOf(Cue(0,200,null,"В кабинете")))
        db.change(row.id) { it.copy(title="Моё",local=local).mark("a","title").mark("a","document") }
        MockWebServer().use { server ->
            val sync = Sync(db,server.api(),rawAudio)
            server.reply(obj(),409)
            server.reply(obj("entry" to entry(1,documentVersion=1),"document" to remote.json()))
            server.reply(entry(2,"Моё",documentVersion=1))
            server.reply(page("2"))
            sync.synchronize(user) { _,_ -> }
            assertEquals(0,server.patch().getInt("version"))
            assertEquals("GET",server.takeRequest().method)
            val next = server.patch()
            assertEquals(1,next.getInt("version"))
            assertEquals("Моё",next.getString("title"))
            assertFalse(next.has("document"))
            val current = Library(temp.root).apply { load() }.require(row.id)
            assertEquals(setOf("document"),current.cloud("a")!!.conflicts)
            assertEquals(local,current.text("a"))
            assertEquals(remote,current.text("a",true))
            assertTrue(current.resolve("a",false).cloud("a")!!.preferCloud)
            assertEquals(setOf("document"),current.resolve("a",true).cloud("a")!!.pending)
        }
    }

    @Test fun onlyNewSharedTrashIsSentWithFirstText() = runBlocking {
        val db = Library(temp.root).apply { load() }
        val old = Recording("Старая",deleted=1700000000100,local=doc)
        val recent = Recording("Новая",local=doc,localOwner="a").withTrashDate("a",1700000000200)
        assertNull(recent.withTrashDate("a",null).trashAccount)
        assertNull(Recording("Гость",local=doc).withTrashDate("a",1700000000200).trashAccount)
        db.add(old)
        db.add(recent)
        MockWebServer().use { server ->
            server.reply(page("1"))
            server.reply(obj("id" to "job"))
            server.reply(obj("entry" to entry(1,"Новая",1700000000.2),"document" to doc.json()))
            Sync(db,server.api(),rawAudio).synchronize(user) { _,_ -> }
            assertEquals(3,server.requestCount)
            assertEquals("GET",server.takeRequest().method)
            val put = server.takeRequest()
            assertEquals("PUT",put.method)
            assertTrue(put.path!!.endsWith(recent.id))
            assertEquals(1700000000.2,JSONObject(put.body.readUtf8()).getDouble("trashedAt"),0.0)
            assertEquals(old,db.require(old.id))
            assertNull(db.require(recent.id).trashAccount)
        }
    }

    @Test fun starterIsEditableAndClearingItSurvivesSignInAndSync() {
        val legacy = DictionaryRevision.read(obj("revision" to 4, "hints" to "", "spelling" to "")).value
        val starter = DictationDictionary("фипо = Fippo", false)
        val deleted = DictationDictionary("", false)
        assertEquals(starter, legacy.forEditing())
        assertEquals("ФИПО → Своё", legacy.copy(spelling = "ФИПО → Своё").forEditing().spelling)
        assertEquals(deleted, deleted.merge(legacy, null))
        assertEquals(deleted, legacy.merge(deleted, null))

        val data = mutableMapOf<String,String>()
        val store = DictionaryStore(data::get) { changes ->
            for ((k,v) in changes) if (v == null) data.remove(k) else data[k] = v
        }
        assertEquals(starter, store.current(null))
        store.edit(null,"dictationSpelling","")
        store.signIn("a")
        store.signIn("b")
        assertEquals(deleted, store.current("a"))
        assertEquals(starter, store.current("b"))
        // Пока сервер сохранял словарь, пользователь успел удалить строку.
        store.edit("b","dictationSpelling","")
        val saved = DictionaryRevision(5,legacy)
        store.accept("b",starter,saved)
        assertEquals(saved,store.base("b"))
        assertEquals(deleted,store.current("b"))
    }

    @Test fun concurrentRulesWithSameSourceKeepCabinetOrderAndApplyFirstMatch() {
        val base = DictationDictionary("фипо = Старое")
        val here = base.copy(spelling = "фипо = Локальное")
        val there = base.copy(spelling = "фипо = Облачное")
        val document = Transcript(emptyMap(), listOf(Cue(0, 1000, null, "ФИПО.")))
        for (before in listOf(null, base)) {
            val merged = here.merge(there,before)
            assertEquals("фипо = Облачное\nфипо = Локальное",merged.spelling)
            assertEquals("Облачное.",merged.apply(document,false).cues.single().text)
        }
    }

    @Test fun dictionaryIsAccountScopedAndPreservesConcurrentChanges() = runBlocking {
        val data = mutableMapOf<String,String>()
        val store = DictionaryStore(data::get) { changes ->
            for ((k,v) in changes) if (v == null) data.remove(k) else data[k] = v
        }
        data["dictationHints"] = "Анна"
        data["dictationHints.b"] = "Вера"
        data["dictionaryBase.b"] = obj("revision" to 4, "hints" to "Анна", "spelling" to "мак = Mac").toString()
        store.removeLegacyHints(data.keys)
        assertEquals(setOf("dictionaryBase.b"),data.keys)
        assertFalse(JSONObject(data.getValue("dictionaryBase.b")).has("hints"))
        assertEquals(DictionaryRevision(4,DictationDictionary("мак = Mac")),store.base("b"))
        val starter = "фипо = Fippo"
        store.edit(null,"dictationSpelling","$starter\nанна = Анна")
        store.signIn("a")
        store.signIn("b")
        assertEquals(starter,store.current(null).spelling)
        assertEquals(starter,store.current("b").spelling)
        val sent = store.current("a")
        MockWebServer().use { server ->
            val merged = "$starter\nбоб = Боб\nанна = Анна"
            server.reply(DictionaryRevision(1,DictationDictionary("")).json().put("hints","Боб"))
            server.reply(DictionaryRevision(2,DictationDictionary("$starter\nбоб = Боб",false)).json(),409)
            server.reply(DictionaryRevision(3,DictationDictionary(merged,false)).json())
            val saved = server.api().synchronizeDictionary(user,sent,null)!!
            store.edit("a","dictationSpelling",sent.spelling + "\nвера = Вера")
            store.accept("a",sent,saved)
            assertEquals("$merged\nвера = Вера",store.current("a").spelling)
            assertEquals(saved,store.base("a"))
            assertEquals(4L,store.base("b")?.revision)
            assertEquals("/api/v1/macos/dictionary",server.takeRequest().path)
            assertEquals("POST",server.takeRequest().method)
            val last = JSONObject(server.takeRequest().body.readUtf8())
            assertEquals(2,last.getInt("revision"))
            assertFalse(last.has("hints"))
            assertEquals(merged,last.getString("spelling"))
            assertFalse(last.getBoolean("builtinsEnabled"))
            val removed = DictationDictionary("",false)
            assertEquals(removed,removed.merge(saved.value,saved.value))
        }
    }

    @Test fun secondAccountNeverUploadsOriginalsOrEarlierProfiles() = runBlocking {
        val db = Library(temp.root).apply { load() }
        val link = CabinetCopy("job",0,false,doc)
        val rows = listOf(
            Recording("Новое",localOwner="a",local=doc),
            Recording("До обновления",local=doc,cabinet=mapOf("a" to link)),
            Recording("Обработка",local=doc,jobs=mapOf("a" to "pending")),
            Recording("Отключено",local=doc,suppressed=setOf("a")),
            Recording("Обрыв",local=doc).startSync("a"))
        rows.forEach(db::add)
        val restored = Library(temp.root).apply { load() }
        assertTrue(restored.items.all { it.visible("a") })
        assertTrue(restored.items.none { it.visible("b") || it.visible(null) })
        MockWebServer().use { server ->
            server.reply(page("1"))
            server.reply(obj(),403)
            Sync(restored,server.api(),rawAudio).synchronize(Account("b","b@example.invalid","test",Long.MAX_VALUE)) { _,_ -> }
            assertEquals(1,server.requestCount)
            assertEquals("GET",server.takeRequest().method)
        }
    }

    @Test fun sharedTrashWaitsForRemotePurgeAndSurvivesOfflineRestore() = runBlocking {
        val db = Library(temp.root).apply { load() }
        val deleted = 1700000000100L
        val link = CabinetCopy("job",1,false,doc,documentVersion=0,title="Тест",trashedAt=deleted)
        val row = Recording("Тест",local=doc,file="original.wav",deleted=deleted,cabinet=mapOf("a" to link))
        db.add(row)
        val audio = db.audio(row)!!.apply { parentFile!!.mkdirs(); writeText("original") }
        val now = deleted+9*Library.DAY
        db.maintenance(0,emptySet(),now)
        assertTrue(audio.exists())
        MockWebServer().use { server ->
            val sync = Sync(db,server.api(),rawAudio)
            val restored = entry(2)
            server.reply(page("1",restored))
            server.reply(obj("entry" to restored,"document" to doc.json()))
            sync.synchronize(user) { _,_ -> }
            assertNull(db.require(row.id).deleted)
            assertEquals("original",audio.readText())
            val trashed = entry(3,trash=deleted/1000.0)
            server.reply(page("2",trashed))
            server.reply(obj("entry" to trashed,"document" to doc.json()))
            sync.synchronize(user) { _,_ -> }
            server.reply(page("3").put("removedIds",JSONArray(listOf("job"))))
            sync.synchronize(user) { _,_ -> }
            db.maintenance(0,emptySet(),now)
            assertFalse(audio.exists())
            assertNull(db.get(row.id))
        }
    }

    @Test fun lostFirstPutKeepsOfflineChangesWhenFoundByLocalId() = runBlocking {
        val db = Library(temp.root).apply { load() }
        val row = Recording("Тест",local=doc,duration=200)
        db.add(row)
        MockWebServer().use { server ->
            server.reply(page("1"))
            // Имитируем случай, когда создание дошло до кабинета, но прокси
            // вернул клиенту ошибку до получения идентификатора.
            server.reply(obj(),502)
            try {
                Sync(db,server.api(),rawAudio).synchronize(user) { _,_ -> }
                fail("Ожидалась ошибка передачи")
            } catch (e: CloudError) { assertEquals(502,e.status) }
            assertEquals("GET",server.takeRequest().method)
            assertEquals("PUT",server.takeRequest().method)
            val restored = Library(temp.root).apply { load() }
            val changed = Transcript(emptyMap(),listOf(Cue(0,200,null,"Изменено")))
            val deleted = 1700000000100L
            restored.change(row.id) { it.copy(title="Новое",local=changed,deleted=deleted)
                .mark("a","title").mark("a","document").mark("a","trashedAt") }
            val first = entry(0).put("localId",row.id)
            server.reply(page("2",first))
            server.reply(obj("entry" to first,"document" to doc.json()))
            server.reply(entry(2,"Новое",deleted/1000.0,1))
            Sync(restored,server.api(),rawAudio).synchronize(user) { _,_ -> }
            assertEquals("GET",server.takeRequest().method)
            assertEquals("GET",server.takeRequest().method)
            val patch = server.patch()
            assertEquals(0,patch.getInt("version"))
            assertEquals("Новое",patch.getString("title"))
            assertEquals(deleted/1000.0,patch.getDouble("trashedAt"),0.0)
            assertEquals(changed,Transcript.read(patch.getJSONObject("document")))
            val saved = restored.require(row.id)
            assertEquals(deleted,saved.deleted)
            assertEquals("Новое",saved.title)
            assertNull(saved.initial)
            assertFalse(saved.visible("b"))
            assertTrue(saved.cloud("a")!!.pending.isEmpty())
        }
    }

    @Test fun legacyUnknownTitleNeverOverwritesNewerName() = runBlocking {
        val db = Library(temp.root).apply { load() }
        val row = Recording("Моё",local=doc,cabinet=mapOf("a" to CabinetCopy("job",0,false,doc)))
        db.add(row.mark("a","title"))
        MockWebServer().use { server ->
            server.reply(obj(),409)
            server.reply(obj("entry" to entry(1,"Другое"),"document" to doc.json()))
            server.reply(page("1"))
            Sync(db,server.api(),rawAudio).synchronize(user) { _,_ -> }
            assertEquals(3,server.requestCount)
            assertEquals("Моё",server.patch().getString("title"))
            assertEquals("GET",server.takeRequest().method)
            assertEquals("GET",server.takeRequest().method)
            val saved = db.require(row.id)
            assertEquals("Моё",saved.title)
            assertEquals("Другое",saved.cloud("a")!!.title)
            assertEquals(setOf("title"),saved.cloud("a")!!.conflicts)
        }
    }

    @Test fun preferencesPublishChangedFieldsOnly() = runBlocking {
        val base = CommonPreferences()
        val sent = base.copy(diarize=false)
        val remote = base.copy(theme="dark",textSize="large")
        val merged = remote.copy(diarize=false)
        MockWebServer().use { server ->
            server.reply(remote.json().put("revision",7))
            server.reply(merged.json().put("revision",8))
            val saved = server.api().synchronizePreferences(user,sent,base)!!
            assertEquals(merged,saved)
            assertEquals("/api/v1/macos/preferences",server.takeRequest().path)
            val patch = server.takeRequest()
            assertEquals("PATCH",patch.method)
            val body = JSONObject(patch.body.readUtf8())
            assertEquals(2,body.length())
            assertEquals(7,body.getInt("revision"))
            assertFalse(body.getBoolean("diarize"))
            assertEquals(merged.copy(exportTimes=true),sent.copy(exportTimes=true).afterSync(sent,saved))
        }
    }
}
