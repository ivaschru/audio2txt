package ru.audio2txt.android

import org.json.JSONArray
import org.json.JSONObject

/** Снимки содержат уже показанную разбивку. Они хранятся только в индексе
 * устройства. В сетевой документ уходит ровно выбранный пользователем текст. */
data class TextHistory(
    val original: Transcript? = null,
    val previous: Transcript? = null,
    val preview: Transcript? = null,
    val disputed: List<Int>? = null
) {
    fun json() = obj("original" to original?.json(),"previous" to previous?.json(),
        "preview" to preview?.json(),"disputed" to disputed?.let { JSONArray(it) })

    companion object {
        fun read(data: JSONObject) = TextHistory(
            data.optJSONObject("original")?.let(Transcript::read),
            data.optJSONObject("previous")?.let(Transcript::read),
            data.optJSONObject("preview")?.let(Transcript::read),
            data.optJSONArray("disputed")?.let { a -> List(a.length()) { a.getInt(it) } })
    }
}

// До привязки гостевого оригинала история переходит вместе с ним. После
// привязки не обращаемся к снимкам другого профиля даже у старых записей.
fun Recording.history(account: String?) = histories[account.orEmpty()] ?: histories[""] ?: TextHistory()
fun Recording.remember(account: String?, value: TextHistory) =
    copy(histories=(histories - "") + (account.orEmpty() to value))

fun Recording.recognized(account: String?, result: Recognized): Recording {
    val h = history(account)
    val existing = readingText(account,cloud(account)?.preferCloud == true)
    val row = copy(duration=result.duration,localOwner=if (owner == null) account else localOwner)
    if (existing != null) {
        check(h.preview == null) { "Сначала выберите вариант новой расшифровки." }
        return row.remember(account,h.copy(original=h.original ?: existing,preview=result.document.paragraphs()))
    }
    return row.copy(local=result.document,localEdited=false,saved=System.currentTimeMillis())
        .mark(account,"document")
}

data class MergeResult(val text: Transcript, val disputed: List<Int>)

/** У реплики нет стабильного идентификатора на сервере. Индекс подходит
 * только для уникальных одинаковых интервалов. После сдвига, разбиения
 * или спорного переименования сравниваем целиком, не угадывая соответствие. */
internal fun mergeEdits(base: Transcript, local: Transcript, remote: Transcript): MergeResult? {
    if (base == remote || remote == local) return MergeResult(local,emptyList())
    if (base == local) return MergeResult(remote,emptyList())
    if (base.cues.size != local.cues.size || base.cues.size != remote.cues.size) return null
    val names = remote.speakers.toMutableMap()
    for (id in base.speakers.keys + local.speakers.keys) {
        val before = base.speakers[id]
        val here = local.speakers[id]
        if (here == before) continue
        if (names[id] != before && names[id] != here) return null
        if (here == null) names.remove(id) else names[id] = here
    }
    val seen = mutableSetOf<Pair<Long,Long>>()
    val disputed = mutableListOf<Int>()
    val cues = base.cues.mapIndexed { i, old ->
        val here = local.cues[i]
        val there = remote.cues[i]
        if (!seen.add(old.start to old.end) || here.start != old.start || here.end != old.end ||
            there.start != old.start || there.end != old.end) return null
        val pick = if (here == old) there else here
        if (here != old && there != old && here != there) {
            if (there.speaker != null && there.speaker !in names) return null
            disputed += i
        }
        if (pick.speaker != null && pick.speaker !in names) return null
        pick
    }
    return MergeResult(Transcript(names,cues),disputed)
}

/** Фиксируем обе стороны на время показа редактора. Блокировки диска
 * во время ввода нет. Сравнение при записи выполняется под Library.change. */
internal data class EditSession(val source: Recording, val account: String?, val preferCloud: Boolean) {
    private val cabinet = source.cabinet[account]
    private val history = source.history(account)
    private val conflict = cabinet?.conflicts?.contains("document") == true
    private val current = checkNotNull(source.readingText(account,preferCloud && !conflict))
    private val remote = if (conflict) source.readingText(account,true) else null
    private val other = if (source.local != null && cabinet != null && !conflict)
        source.readingText(account,!preferCloud)?.takeUnless { it == current } else null

    fun json() = history.json().put("id",source.id).put("duration",source.duration)
        .put("current",current.json()).put("conflict",remote?.json()).put("other",other?.json())
        .put("otherTitle",if (preferCloud) "Текст на Android" else "Текст из кабинета")

    private fun sameDocument(other: CabinetCopy?): Boolean {
        if (cabinet == null || other == null) return other == cabinet
        return other.id == cabinet.id && other.documentVersion == cabinet.documentVersion &&
            other.text == cabinet.text && other.preferCloud == cabinet.preferCloud &&
            other.conflicts.contains("document") == conflict
    }

    fun apply(live: Recording, request: JSONObject): Recording {
        check(live.id == source.id && live.visible(account) && live.deleted == null &&
            live.local == source.local && live.localEdited == source.localEdited &&
            live.history(account) == history && sameDocument(live.cabinet[account])) {
            "Текст успел измениться. Откройте актуальную версию и сравните правки."
        }
        val mode = request.getString("mode")
        check(!conflict || mode == "conflict") { "Сначала сравните правки." }
        val chosen = when (mode) {
            "edit" -> Transcript.read(request.getJSONObject("document"))
            "original" -> checkNotNull(history.original)
            "previous" -> checkNotNull(history.previous)
            "other" -> checkNotNull(other)
            "preview" -> if (request.optBoolean("keep")) current else checkNotNull(history.preview)
            "conflict" -> {
                val there = checkNotNull(remote)
                if (history.disputed == null) {
                    if (request.optBoolean("keep")) current else there
                } else {
                    val picks = request.getJSONArray("selected")
                    val indices = List(picks.length()) { picks.getInt(it) }.toSet()
                    current.copy(cues=current.cues.mapIndexed { i,cue ->
                        if (i in indices && i in history.disputed) there.cues[i] else cue
                    })
                }
            }
            else -> error("Неизвестный вариант текста.")
        }
        val next = history.copy(original=history.original ?: current,
            previous=if (chosen != current) current else history.previous,
            preview=if (mode == "preview") null else history.preview,disputed=null)
        val row = live.remember(account,next)
        if (!conflict && chosen == current) return row
        // mark снимает конфликт только текста. Независимые решения
        // о переименовании или корзине не сбрасываются вместе с ним.
        val edited = row.copy(local=chosen,localEdited=true,
            localOwner=if (row.owner == null) account else row.localOwner)
        if (conflict && chosen == remote && account != null) {
            val link = checkNotNull(edited.cloud(account))
            return edited.copy(cabinet=edited.cabinet + (account to link.copy(
                conflicts=link.conflicts - "document",pending=link.pending - "document",preferCloud=false)))
        }
        return edited.mark(account,"document")
    }
}
