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
    // Для паузы важны границы соседних фрагментов. Конец всей реплики может быть позже.
    // При вложенных репликах конец субтитра должен покрывать их все.
    fun paragraphs(): Transcript {
        val cues = withLeadingWords()
        // В справочнике могут оставаться лишние имена. Старое правило
        // для предлога в монологе опирается на реально встреченные ID.
        val soleSpeaker = cues.asSequence().mapNotNull { it.speaker?.takeIf(String::isNotBlank) }
            .distinct().singleOrNull()
        val result = mutableListOf<Cue>()
        // Длинная реплика другого участника может перекрывать несколько
        // коротких. Переносим самый поздний конец через границы абзацев.
        var latestEnd = 0L
        var first = 0
        while (first < cues.size) {
            val cue = cues[first]
            var next = first + 1
            var end = cue.end
            val text = StringBuilder(cue.text.trim())
            while (next < cues.size && !cue.speaker.isNullOrBlank()) {
                val previous = cues[next - 1]
                val part = cues[next]
                if (endsSentence(previous.text)) break
                if (part.speaker != cue.speaker) {
                    val right = cues.getOrNull(next + 1) ?: break
                    if (!part.speaker.isNullOrBlank() || maxOf(latestEnd, end) > part.start ||
                        !continuesPhrase(previous, part, right, soleSpeaker == cue.speaker)) break
                } else if (part.start - previous.end > 3000) break
                text.append(' ').append(part.text.trim())
                end = maxOf(end, part.end)
                next++
            }
            latestEnd = maxOf(latestEnd, end)
            result += cue.copy(text=text.toString(),end=end)
            first = next
        }
        return copy(cues=result)
    }

    // Отмечаем начало правой фразы только в представлении. Опоры всегда
    // берём из исходных реплик. Более ранняя длинная реплика тоже может
    // перекрывать слово и мешать уверенно определить голос.
    private fun withLeadingWords(): List<Cue> {
        var displayCues: MutableList<Cue>? = null
        var latestEnd = 0L
        for ((index, part) in cues.withIndex()) {
            if (index > 0 && index < cues.lastIndex && part.speaker.isNullOrBlank() &&
                latestEnd <= part.start && startsNextSentence(cues[index - 1], part, cues[index + 1])) {
                val rows = displayCues ?: cues.toMutableList().also { displayCues = it }
                rows[index] = part.copy(speaker = cues[index + 1].speaker)
            }
            latestEnd = maxOf(latestEnd, part.end)
        }
        return displayCues ?: cues
    }

    companion object {
        private val prepositions = setOf("в", "во", "к", "ко", "с", "со", "у", "о", "об", "из", "на",
            "по", "за", "от", "до", "для", "под", "при", "без", "про", "над", "через")

        private val answers = setOf("да", "нет", "ага", "угу", "неа", "ок", "окей", "ладно", "хорошо",
            "понятно", "конечно", "спасибо")

        private fun endsSentence(text: String): Boolean =
            text.trimEnd().trimEnd('»','”','’','"','\'',')',']').trimEnd().lastOrNull()?.let { it in ".!?…" } == true

        private fun startsNextSentence(left: Cue, part: Cue, right: Cue): Boolean {
            if (left.speaker.isNullOrBlank() || left.speaker != right.speaker ||
                part.end - part.start !in 1L..250L || right.start - part.end !in 0L..200L ||
                right.start - left.end > 3000 || !endsSentence(left.text)) return false
            val word = part.text.trim()
            // «Угу» и другие ответы могут прозвучать между двумя фразами
            // одного человека. Даже очень короткий ответ остаётся отдельным.
            return word.firstOrNull()?.isUpperCase() == true && word.all(Char::isLetter) &&
                word.lowercase() !in answers && right.text.trimStart().firstOrNull()?.isLowerCase() == true
        }

        // Вызывается для пропуска между исходными фрагментами. Участники
        // остальной беседы не мешают продолжить фразу того же человека.
        private fun continuesPhrase(left: Cue, part: Cue, right: Cue, monologue: Boolean): Boolean {
            if (right.speaker != left.speaker || part.start >= part.end || part.end > right.start ||
                right.start - left.end > 3000) return false
            val original = part.text.trim()
            val text = original.lowercase()
            if (monologue && text in prepositions) return true

            // Фрагмент до секунды рядом хотя бы с одной частью реплики.
            // Отдельный ответ может быть сказан другим человеком, даже
            // когда по краям один голос. Исключение для вставного «…, да, …»
            // на одном кадре GigaAM непосредственно после запятой.
            val before = part.start - left.end
            val after = right.start - part.end
            if (part.end - part.start > 1000) return false
            // Группы разрядов в «18 000» можно разделить паузой внутри
            // общего трёхсекундного интервала. На слова это не переносим.
            if (text.length == 3 && text.all(Char::isDigit) &&
                left.text.trimEnd().lastOrNull()?.isDigit() == true) return true
            if (minOf(before, after) > 400) return false
            // Для нескольких слов проверяем оба края и начало ответа.
            if (original.any(Char::isWhitespace) &&
                (original.first().isUpperCase() || maxOf(before, after) > 400)) return false
            if (text.trim { it in " ,:;–—-«»“”\"'().!?…" } in answers) {
                return original == "да," && left.text.trimEnd().endsWith(',') &&
                    part.end - part.start == 40L && before <= 400
            }
            // После завершающей точки внешний цикл откроет новую реплику.
            val closes = text.endsWith('.') && before <= 400 && right.text.trimStart().firstOrNull()?.isUpperCase() == true
            return (if (closes) text.dropLast(1) else text).none { it in ".!?…" }
        }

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

// Версия записи меняется и при переименовании. Только documentVersion
// определяет, редактировали ли разбивку текста. Старый сервер отдаёт version.
data class CabinetCopy(val id: String, val version: Long, val audio: Boolean, val text: Transcript?,
    val documentVersion: Long = version, val title: String? = null, val trashedAt: Long? = null,
    val pending: Set<String> = emptySet(), val conflicts: Set<String> = emptySet(),
    val preferCloud: Boolean = false, val sourceClient: String? = null) {
    fun json() = obj("id" to id, "version" to version, "audio" to audio, "text" to text?.json(), "sourceClient" to sourceClient,
        "documentVersion" to documentVersion, "title" to title, "trashedAt" to trashedAt,
        "pending" to JSONArray(pending), "conflicts" to JSONArray(conflicts), "preferCloud" to preferCloud)
    companion object {
        fun read(value: JSONObject): CabinetCopy {
            fun names(key: String) = value.optJSONArray(key)?.let { list -> list.list { list.getString(it) }.toSet() }.orEmpty()
            return CabinetCopy(value.getString("id"), value.getLong("version"), value.getBoolean("audio"),
                value.optJSONObject("text")?.let(Transcript::read), value.optLong("documentVersion", value.getLong("version")),
                value.stringOrNull("title"), value.longOrNull("trashedAt"), names("pending"), names("conflicts"),
                value.optBoolean("preferCloud"),value.stringOrNull("sourceClient"))
        }
    }
}

/** До получения серверного id восстановить исходное состояние по
 * CabinetCopy нельзя. Храним снимок вместе с записью до ответа PUT или
 * обнаружения того же localId в выдаче после обрыва связи. */
data class InitialSync(val title: String, val text: Transcript?, val deleted: Long?, val duration: Long) {
    fun json() = obj("title" to title,"text" to text?.json(),"deleted" to deleted,"duration" to duration)
    companion object {
        fun read(data: JSONObject) = InitialSync(data.getString("title"),
            data.optJSONObject("text")?.let(Transcript::read),data.longOrNull("deleted"),data.getLong("duration"))
    }
}

// Отдельный снимок для каждого задания. Старый индекс с одним jobs
// можно открыть как раньше, без разрешения на автоматическое списание.
data class CloudStart(val job: String, val spelling: String, val builtins: Boolean,
                      val card: String? = null, val preview: Boolean = false) {
    internal fun dictionary() = DictationDictionary(spelling,builtins)
    fun json() = dictionary().json().put("job",job).put("card",card).put("preview",preview)
    companion object {
        fun read(o: JSONObject) = CloudStart(o.getString("job"),
            o.getString("spelling"),o.getBoolean("builtinsEnabled"),
            o.stringOrNull("card"),o.optBoolean("preview"))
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
    // owner определяет, пришла ли запись из кабинета. Для оригинала
    // дата создания остаётся достоверной и после привязки к профилю.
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
    val localEdited: Boolean = false,
    // До первого PUT у записи нет CabinetCopy. Отмечаем только новый перенос
    // пользователем, чтобы не выгрузить старую локальную корзину при обновлении.
    val trashAccount: String? = null,
    val localOwner: String? = null,
    val initial: InitialSync? = null,
    val cloudStarts: Map<String,CloudStart> = emptyMap(),
    val histories: Map<String,TextHistory> = emptyMap()
) {
    // Гостевой оригинал закрепляем за профилем до отправки, включая
    // случай, когда соединение оборвалось до первого ответа.
    fun startSync(account: String): Recording {
        check(visible(account)) { "Запись принадлежит другому аккаунту." }
        if (initial != null) return this
        // Первичная отправка сохраняет исходник. Ручная разбивка затем
        // публикуется версионным PATCH, как правка уже связанной записи.
        val original = if (localEdited) history(account).original else null
        return copy(localOwner=account,initial=InitialSync(title,original ?: local,
            deleted.takeIf { trashAccount == account },duration))
    }

    // Удаление и восстановление используют одну очередь в обоих режимах.
    // Для старой локальной корзины нет команды на сервере, которую надо
    // отменить. Гостевая запись тоже не получает владельца от одного свайпа.
    fun withTrashDate(account: String?, date: Long?): Recording {
        val updated = copy(deleted = date)
        if (account == null) return updated
        val link = cloud(account)
        if (link == null && localOwner != account && trashAccount != account) return updated
        if (date == null && link?.trashedAt == null && link?.pending?.contains("trashedAt") != true)
            return updated.copy(trashAccount = null)
        return updated.mark(account, "trashedAt")
    }

    fun mark(account: String?, field: String): Recording {
        val copy = cloud(account)
        if (account == null || copy == null)
            return if (field == "trashedAt") copy(trashAccount = account.takeIf {
                deleted != null && local != null && it !in suppressed
            }) else this
        // Первый текст к карточке без документа отправляется через PUT по
        // тому же UUID. PATCH меняет только уже существующую расшифровку.
        if (field == "document" && copy.text == null) return this
        val updated = copy.copy(pending = copy.pending + field, conflicts = copy.conflicts - field,
            preferCloud = copy.preferCloud && field != "document")
        return copy(cabinet = cabinet + (account to updated))
    }

    // Конфликт не означает разрешение перезаписать чужую версию. Обе
    // копии уже сохранены на телефоне. Повторный запуск синхронизации
    // отправит только явно выбранные пользователем местные изменения.
    fun resolve(account: String, keepLocal: Boolean): Recording {
        val remote = cloud(account) ?: return this
        val fields = remote.conflicts
        val selected = remote.copy(conflicts = emptySet(),
            pending = if (keepLocal) remote.pending + fields else remote.pending,
            preferCloud = if ("document" in fields) !keepLocal else remote.preferCloud)
        return copy(cabinet = cabinet + (account to selected),
            title = if (!keepLocal && "title" in fields) remote.title ?: title else title,
            deleted = if (!keepLocal && "trashedAt" in fields) remote.trashedAt else deleted)
    }


    // Локальную копию в общей корзине нельзя очищать раньше публикации
    // переноса. Иначе после перезапуска отправлять будет уже нечего.
    val hasPendingTrash get() = trashAccount != null || initial != null || cabinet.values.any {
        it.pending.isNotEmpty() || it.conflicts.isNotEmpty()
    }
    // Перед очисткой общей корзины ждём подтверждения окончательного
    // удаления. За неделю без сети запись могли восстановить в кабинете.
    val sharedTrash get() = hasPendingTrash || cabinet.any { (account,remote) ->
        account !in suppressed && remote.trashedAt != null
    }

    val recordedAt: Double? get() = if (owner == null) created / 1000.0 else cloudRecordedAt
    fun visible(account: String?): Boolean {
        (owner ?: localOwner ?: trashAccount)?.let { return account == it }
        // Миграция библиотек без localOwner. Старая версия разрешала
        // несколько подключений. Не назначаем произвольный профиль и
        // не отдаём записи новому аккаунту при смене пользователя.
        if (cabinet.isNotEmpty() || jobs.isNotEmpty())
            return account != null && (account in cabinet || account in jobs)
        return suppressed.isEmpty() || account in suppressed
    }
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
        val edited = if (remote != null && (preferCloud || local == null)) remote.documentVersion > 0 else localEdited
        return if (edited) selected else selected.paragraphs()
    }

    /** This projection is also the boundary for the UI. Never send another
     * account's documents, job identifiers or cached text to the renderer. */
    fun view(account: String?, detail: Boolean): JSONObject {
        val remote = cloud(account)
        val result = obj("id" to id, "title" to title, "created" to created, "duration" to duration,
            "audio" to (file != null), "text" to (text(account) != null), "deleted" to deleted,
            "sharedTrash" to sharedTrash,
            "cloud" to (remote != null), "cloudText" to (remote?.text != null),
            "sourceClient" to remote?.sourceClient, "hasLocal" to (local != null),
            "cloudAudio" to (remote?.audio == true), "job" to (account != null && account in jobs))
        if (remote != null && remote.conflicts.isNotEmpty()) {
            result.put("conflicts", JSONArray(remote.conflicts))
            result.put("remoteTitle", remote.title)
        }
        if (detail) {
            result.put("preferCloud", remote?.preferCloud == true)
            val h = history(account)
            result.put("preview",h.preview != null)
            result.put("versions",h.original != null || h.previous != null || h.preview != null)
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
        "localEdited" to localEdited, "trashAccount" to trashAccount,
        "localOwner" to localOwner, "initial" to initial?.json(),
        "cloudStarts" to JSONObject(cloudStarts.mapValues { it.value.json() }),
        "histories" to JSONObject(histories.mapValues { it.value.json() }))

    companion object {
        fun read(o: JSONObject): Recording {
            val skipped = o.optJSONArray("suppressed") ?: JSONArray()
            return Recording(o.getString("title"), o.getString("id"), o.getLong("created"),
                o.getLong("duration"), o.stringOrNull("file"), o.optJSONObject("local")?.let(Transcript::read),
                o.longOrNull("saved"), o.longOrNull("deleted"), o.stringOrNull("owner"),
                o.optJSONObject("cabinet")?.mapValues { v,k -> CabinetCopy.read(v.getJSONObject(k)) }.orEmpty(),
                o.optJSONObject("jobs")?.mapValues { v,k -> v.getString(k) }.orEmpty(),
                skipped.list { skipped.getString(it) }.toSet(),
                if (o.isNull("cloudRecordedAt")) null else o.getDouble("cloudRecordedAt"), o.optBoolean("localEdited"), o.stringOrNull("trashAccount"),
                o.stringOrNull("localOwner"),o.optJSONObject("initial")?.let(InitialSync::read),
                o.optJSONObject("cloudStarts")?.mapValues { v,k -> CloudStart.read(v.getJSONObject(k)) }.orEmpty(),
                o.optJSONObject("histories")?.mapValues { v,k -> TextHistory.read(v.getJSONObject(k)) }.orEmpty())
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
    const val MEETING_HEADER = 60
    // Тот же RIFF-маркер, что у meeting-wav.mjs. Имя используется только
    // при восстановлении незакрытого файла из capture.json после сбоя.
    fun header(length: Long, meeting: Boolean = false): ByteArray {
        val size = if (meeting) MEETING_HEADER else HEADER
        val stride = if (meeting) 4 else 2
        return ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN).apply {
            put("RIFF".toByteArray()); putInt((size - 8 + length).toInt()); put("WAVEfmt ".toByteArray())
            putInt(16); putShort(1); putShort((stride / 2).toShort()); putInt(RATE); putInt(RATE * stride)
            putShort(stride.toShort()); putShort(16)
            if (meeting) { put("a2tx".toByteArray()); putInt(8); put("mic+sys1".toByteArray()) }
            put("data".toByteArray()); putInt(length.toInt())
        }.array()
    }
    fun finalize(file: File, meeting: Boolean = false): Long {
        val size = if (meeting) MEETING_HEADER else HEADER
        val stride = if (meeting) 4 else 2
        val length = (file.length() - size) / stride * stride
        if (length <= 0) return 0
        RandomAccessFile(file, "rw").use { out ->
            out.setLength(size + length)
            out.write(header(length,meeting))
            out.fd.sync()
        }
        return length * 1000 / (RATE * stride)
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
            // Убираем старое поле из сохранённых запросов до возобновления
            // загрузок. Не пересобираем индекс через Recording, чтобы сохранить
            // остальные поля и незавершённые операции без изменений.
            var changed = false
            for (i in 0 until rows.length()) {
                val starts = rows.getJSONObject(i).optJSONObject("cloudStarts") ?: continue
                for (id in starts.keys()) {
                    if (starts.getJSONObject(id).remove("hints") != null) changed = true
                }
            }
            if (changed) index.atomicBytes(state.toString().toByteArray())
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
        val ms = Wave.finalize(file, row.file == "meeting.wav")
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
                row.deleted != null -> if (!row.sharedTrash && now - row.deleted >= 7 * DAY) {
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
