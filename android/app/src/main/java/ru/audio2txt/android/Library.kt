package ru.audio2txt.android

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** All time values used by the transcript are integer milliseconds. No
 * rounding to seconds, resorting overlaps or guessing unnamed speakers. */
data class Cue(val start: Long, val end: Long, val speaker: String?, val text: String) {
    fun json() = obj("start" to start, "end" to end, "speaker" to speaker, "text" to text)
}

fun obj(vararg values: Pair<String, Any?>) = JSONObject().apply {
    for ((key, value) in values) put(key, value ?: JSONObject.NULL)
}
fun JSONObject.stringOrNull(key: String) = if (isNull(key)) null else getString(key)
fun JSONObject.longOrNull(key: String) = if (isNull(key)) null else getLong(key)
private fun <T> JSONObject.mapValues(read: (JSONObject, String) -> T): Map<String,T> =
    keys().asSequence().associateWith { key -> read(this, key) }
private fun <T> JSONArray.list(read: (Int) -> T): List<T> = List(length(), read)

data class Transcript(val speakers: Map<String, String>, val cues: List<Cue>) {
    fun json() = obj("speakers" to JSONObject(speakers), "cues" to JSONArray(cues.map { it.json() }))
    // Одинаковая проекция для карточки, поиска, буфера и всех экспортов.
    // Сравниваем соседние исходные интервалы, а не конец всего абзаца.
    // При вложенных репликах конец субтитра должен покрывать их все.
    fun paragraphs(): Transcript {
        val result = mutableListOf<Cue>()
        var first = 0
        while (first < cues.size) {
            val cue = cues[first]
            var next = first + 1
            var end = cue.end
            val text = StringBuilder(cue.text.trim())
            while (next < cues.size && !cue.speaker.isNullOrBlank()) {
                val previous = cues[next - 1]
                val part = cues[next]
                val tail = previous.text.trimEnd().trimEnd('»','”','’','"','\'',')',']').trimEnd()
                if (part.speaker != cue.speaker || part.start - previous.end > 3000 ||
                    (tail.isNotEmpty() && tail.last() in ".!?…")) break
                text.append(' ').append(part.text.trim())
                end = maxOf(end, part.end)
                next++
            }
            result += cue.copy(text=text.toString(),end=end)
            first = next
        }
        return copy(cues=result)
    }

    companion object {
        fun read(value: JSONObject): Transcript {
            val names = value.optJSONObject("speakers")?.mapValues { o, k -> o.getString(k) }.orEmpty()
            val rows = value.getJSONArray("cues")
            return Transcript(names, rows.list { i ->
                val row = rows.getJSONObject(i)
                Cue(row.getLong("start"), row.getLong("end"), row.stringOrNull("speaker"), row.getString("text"))
            })
        }
    }
}

data class CabinetCopy(val id: String, val version: Long, val audio: Boolean, val text: Transcript) {
    fun json() = obj("id" to id, "version" to version, "audio" to audio, "text" to text.json())
    companion object {
        fun read(value: JSONObject) = CabinetCopy(value.getString("id"), value.getLong("version"),
            value.getBoolean("audio"), Transcript.read(value.getJSONObject("text")))
    }
}

data class Recording(
    val title: String,
    val id: String = UUID.randomUUID().toString(),
    val created: Long = System.currentTimeMillis(),
    val duration: Long = 0,
    val file: String? = null,
    val local: Transcript? = null,
    val saved: Long? = null,
    val deleted: Long? = null,
    // A row discovered in a remote library belongs to just that account.
    // User-made files remain visible after logout, but their cloud copies
    // and pending server jobs are selected strictly by the signed-in user.
    val owner: String? = null,
    val cabinet: Map<String,CabinetCopy> = emptyMap(),
    val jobs: Map<String,String> = emptyMap(),
    val suppressed: Set<String> = emptySet(),
    // Для копии из кабинета created мог означать момент загрузки. Только явная
    // дата от сервера разрешает передавать её при повторной отправке. Храним
    // исходные секунды отдельно, чтобы не терять дробную часть при пересылке.
    val cloudRecordedAt: Double? = null,
    // При удалении из кабинета его единственный текст может перейти в local.
    // Тогда у нас уже не будет версии документа, сохраняем признак отдельно.
    val localEdited: Boolean = false
) {
    val recordedAt: Double? get() = if (owner == null) created / 1000.0 else cloudRecordedAt
    fun visible(account: String?) = owner == null || owner == account
    // После удаления в кабинете оставляем последнюю локальную копию в
    // пределах того же аккаунта. Она доступна для чтения и экспорта, но
    // у неё уже нет ссылки на сервер, аудио или автоматической отправки.
    fun cloud(account: String?) = account?.takeUnless { it in suppressed }?.let { cabinet[it] }
    fun text(account: String?, preferCloud: Boolean = false): Transcript? {
        val remote = cabinet[account]?.text
        return if (preferCloud) remote ?: local else local ?: remote
    }

    fun readingText(account: String?, preferCloud: Boolean = false): Transcript? {
        val remote = cabinet[account]
        val selected = text(account, preferCloud) ?: return null
        // Ненулевая версия кабинета означает правку в редакторе. Уважать
        // её надо только на вкладке этого документа, независимо от локального.
        val edited = if (remote != null && (preferCloud || local == null)) remote.version > 0 else localEdited
        return if (edited) selected else selected.paragraphs()
    }

    /** This projection is also the boundary for the UI. Never send another
     * account's documents, job identifiers or cached text to the renderer. */
    fun view(account: String?, detail: Boolean): JSONObject {
        val remote = cloud(account)
        val result = obj("id" to id, "title" to title, "created" to created, "duration" to duration,
            "audio" to (file != null), "text" to (text(account) != null), "deleted" to deleted,
            "cloud" to (remote != null), "hasLocal" to (local != null),
            "cloudAudio" to (remote?.audio == true), "job" to (account != null && account in jobs))
        if (detail) {
            val primary = readingText(account)
            result.put("document", primary?.json())
            if (cabinet[account] != null && local != null) {
                val alternative = readingText(account, preferCloud=true)
                if (alternative != primary) result.put("alternative", alternative?.json())
            }
        }
        return result
    }

    fun json() = obj("id" to id, "title" to title, "created" to created, "duration" to duration,
        "file" to file, "local" to local?.json(), "saved" to saved, "deleted" to deleted,
        "owner" to owner, "cabinet" to JSONObject(cabinet.mapValues { it.value.json() }),
        "jobs" to JSONObject(jobs), "suppressed" to JSONArray(suppressed), "cloudRecordedAt" to cloudRecordedAt,
        "localEdited" to localEdited)

    companion object {
        fun read(o: JSONObject): Recording {
            val skipped = o.optJSONArray("suppressed") ?: JSONArray()
            return Recording(o.getString("title"), o.getString("id"), o.getLong("created"),
                o.getLong("duration"), o.stringOrNull("file"), o.optJSONObject("local")?.let(Transcript::read),
                o.longOrNull("saved"), o.longOrNull("deleted"), o.stringOrNull("owner"),
                o.optJSONObject("cabinet")?.mapValues { v,k -> CabinetCopy.read(v.getJSONObject(k)) }.orEmpty(),
                o.optJSONObject("jobs")?.mapValues { v,k -> v.getString(k) }.orEmpty(),
                skipped.list { skipped.getString(it) }.toSet(),
                if (o.isNull("cloudRecordedAt")) null else o.getDouble("cloudRecordedAt"), o.optBoolean("localEdited"))
        }
    }
}

/** Publish a file only after all of its bytes are durable. Temporary and
 * final paths share a directory, so rename is atomic on Android storage. */
fun File.replaceWith(temp: File) {
    if (!temp.renameTo(this)) throw IOException("Не удалось сохранить файл. Проверьте свободное место.")
}

fun File.atomicBytes(bytes: ByteArray) {
    parentFile?.mkdirs()
    val staged = File(parentFile, "$name.new")
    FileOutputStream(staged).use { out -> out.write(bytes); out.fd.sync() }
    replaceWith(staged)
}

/** A recoverable stream is preferable to a container which only writes its
 * index at stop. The same 16 kHz mono stream can feed GigaAM and playback.
 * Recovery derives length from disk, even after process death mid-buffer. */
object Wave {
    const val RATE = 16000
    const val HEADER = 44
    fun finalize(file: File): Long {
        val length = (file.length() - HEADER) / 2 * 2
        if (length <= 0) return 0
        val header = ByteBuffer.allocate(HEADER).order(ByteOrder.LITTLE_ENDIAN).apply {
            put("RIFF".toByteArray()); putInt((36 + length).toInt()); put("WAVEfmt ".toByteArray())
            putInt(16); putShort(1); putShort(1); putInt(RATE); putInt(RATE * 2)
            putShort(2); putShort(16); put("data".toByteArray()); putInt(length.toInt())
        }
        RandomAccessFile(file, "rw").use { out ->
            out.setLength(HEADER + length)
            out.write(header.array())
            out.fd.sync()
        }
        return length * 1000 / (RATE * 2)
    }
}

/** Transactions are serialized on the IO dispatcher. Each receives the
 * latest state, so a sync reply cannot roll back a concurrent rename. UI
 * reads immutable snapshots. A write failure keeps the old list visible. */
class Library(private val root: File) {
    private val index = File(root, "library.json")
    @Volatile var items: List<Recording> = emptyList()
        private set
    private var loaded = false
    private var cursors = emptyMap<String,String>()
    @Synchronized fun cursor(account: String) = cursors[account]
    private var purges: List<String> = emptyList()
    fun folder(id: String) = File(root,id)
    fun audio(row: Recording) = row.file?.let { File(folder(row.id), it) }
    fun get(id: String) = items.firstOrNull { it.id == id }
    fun require(id: String) = get(id) ?: error("Запись больше недоступна.")

    @Synchronized fun load() {
        if (loaded) return
        root.mkdirs()
        if (index.isFile) {
            val state = JSONObject(index.readText())
            val rows = state.getJSONArray("items")
            items = rows.list { Recording.read(rows.getJSONObject(it)) }
            // У библиотек предыдущей версии нет отметок. Первый запрос
            // поэтому получит полный список с актуальными версиями.
            cursors = state.optJSONObject("cursors")?.mapValues { o,k -> o.getString(k) }.orEmpty()
            val pending = state.optJSONArray("purges") ?: JSONArray()
            purges = pending.list { pending.getString(it) }
        }
        loaded = true
        finishPurges()
        // The sidecar is removed last. A kill between index commit and that
        // removal must not create another copy of a completed recording.
        root.listFiles()?.filter { it.isDirectory }?.forEach { dir ->
            val pending = File(dir,"capture.json")
            if (!pending.exists()) return@forEach
            val row = Recording.read(JSONObject(pending.readText()))
            if (get(row.id) != null) pending.delete()
            else {
                val duration = finishCapture(row)
                if (duration == 0L) dir.deleteRecursively()
            }
        }
    }

    private fun commit(rows: List<Recording>, queue: List<String> = purges, positions: Map<String,String> = cursors) {
        check(loaded) { "Не удалось открыть библиотеку. Данные не перезаписаны." }
        val state = obj("items" to JSONArray(rows.map { it.json() }), "purges" to JSONArray(queue),
            "cursors" to JSONObject(positions))
        index.atomicBytes(state.toString().toByteArray())
        items = rows
        purges = queue
        cursors = positions
    }

    // Курсор и записи меняются одной атомарной заменой файла. Сбой чтения
    // страницы или сохранения не оставит в библиотеке отметку из будущего.
    // При обычном опросе без изменений не сериализуем все тексты заново.
    @Synchronized fun applySync(account: String, cursor: String?, merge: (List<Recording>) -> List<Recording>) {
        val rows = merge(items)
        if (cursor == cursors[account] && rows === items) return
        val positions = if (cursor == null) cursors - account else cursors + (account to cursor)
        commit(rows, positions=positions)
    }

    @Synchronized fun add(row: Recording) = commit(listOf(row) + items)
    @Synchronized fun change(id: String, edit: (Recording) -> Recording): Recording {
        val updated = edit(require(id))
        commit(items.map { if (it.id == id) updated else it })
        return updated
    }

    fun beginCapture(row: Recording): File {
        val sidecar = File(folder(row.id), "capture.json")
        sidecar.atomicBytes(row.json().toString().toByteArray())
        return checkNotNull(audio(row))
    }

    @Synchronized fun finishCapture(row: Recording): Long {
        val file = checkNotNull(audio(row))
        val ms = Wave.finalize(file)
        if (ms > 0) add(row.copy(duration=ms))
        File(folder(row.id), "capture.json").delete()
        return ms
    }

    @Synchronized fun erase(id: String) {
        val row = require(id)
        check(row.deleted != null) { "Сначала переместите запись в «Недавно удалённые»." }
        commit(items - row, purges + id)
        finishPurges()
    }

    @Synchronized fun maintenance(days: Int, busy: Set<String>, now: Long = System.currentTimeMillis()) {
        val retiring = mutableListOf<String>()
        val keep = items.mapNotNull { row ->
            when {
                row.id in busy -> row
                row.deleted != null -> if (now - row.deleted >= 7 * DAY) {
                    retiring += row.id
                    null
                } else row
                // A failed job or an unsaved transcript must never cost the
                // user their only original. No clock starts at capture time.
                days > 0 && row.file != null && !row.file.startsWith("cabinet-") && row.saved != null && row.jobs.isEmpty() &&
                    (row.local != null || row.cabinet.isNotEmpty()) && now - row.saved >= days * DAY -> {
                    retiring += row.id + "/" + row.file
                    row.copy(file=null)
                }
                else -> row
            }
        }
        if (retiring.isNotEmpty()) commit(keep, purges + retiring)
        finishPurges()
    }

    private fun finishPurges() {
        // Queue before unlinking: if storage fails or the process dies after
        // an index write, a later launch finishes just the app-owned copies.
        if (purges.isEmpty()) return
        val pending = purges.filter { name ->
            val old = File(root,name)
            old.exists() && !old.deleteRecursively()
        }
        if (pending.size != purges.size) commit(items,pending)
        if (pending.isNotEmpty()) throw IOException("Не удалось удалить локальный файл. Повторим при следующем запуске.")
    }

    companion object { const val DAY = 86400000L }
}
