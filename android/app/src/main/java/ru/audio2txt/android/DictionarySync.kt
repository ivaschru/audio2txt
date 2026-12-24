package ru.audio2txt.android

import org.json.JSONObject

internal fun DictationDictionary.json() = obj(
    "spelling" to spelling.lines().joinToString("\n"),
    "builtinsEnabled" to builtinsEnabled
)

internal data class DictionaryRevision(val revision: Long, val value: DictationDictionary) {
    fun json(): JSONObject = value.json().put("revision", revision)

    companion object {
        fun read(data: JSONObject) = DictionaryRevision(data.getLong("revision"),
            DictationDictionary(data.getString("spelling"),
                data.optBoolean("builtinsEnabled", true)))
    }
}

/** При первой встрече устройства и кабинета сохраняем строки обеих сторон.
 * В дальнейшем учитываем удаление с любой стороны, сравнивая с последним
 * подтверждённым содержимым. Простого номера версии для этого недостаточно. */
internal fun DictationDictionary.merge(remote: DictationDictionary, base: DictationDictionary?): DictationDictionary {
    fun combine(local: String, server: String, previous: String): String {
        if (local == server || local == previous) return server
        if (server == previous) return local

        // Сохраняем порядок кабинета для одновременных правок. Дописываем
        // новые локальные строки, не возвращая уже удалённые старые.
        fun lines(text: String) = text.lineSequence().map { it.trim() }.filter { it.isNotEmpty() }.toSet()
        val before = lines(previous)
        val here = lines(local)
        val there = lines(server)
        return (there + here).filter { it !in before || (it in here && it in there) }.joinToString("\n")
    }
    // Включаем начальную строку в общую базу даже при первом обмене.
    // Тогда новый телефон не вернёт удалённое на другом устройстве правило.
    val local = forEditing()
    val server = remote.forEditing()
    val before = (base ?: DictationDictionary("")).forEditing()
    return DictationDictionary(combine(local.spelling, server.spelling, before.spelling), false)
}

/** Ключи без суффикса остаются гостевыми. При входе переносим
 * их в профиль ровно один раз, включая обновление со старой версии Android.
 * Все изменения содержимого и общей базы попадают в одну запись настроек. */
internal class DictionaryStore(
    private val read: (String) -> String?,
    private val write: (Map<String, String?>) -> Unit
) {
    private fun key(field: String, id: String?) = if (id == null) field else "$field.$id"
    // Чистим также неактивные аккаунты. В общей базе сохраняем номер
    // ревизии и остальные поля, иначе синхронизация может вернуть удалённое правило.
    fun removeLegacyHints(keys: Set<String>) {
        val changes = mutableMapOf<String,String?>()
        for (name in keys) {
            if (name == "dictationHints" || name.startsWith("dictationHints.")) changes[name] = null
            if (name.startsWith("dictionaryBase.")) {
                val base = JSONObject(read(name) ?: continue)
                if (base.remove("hints") != null) changes[name] = base.toString()
            }
        }
        if (changes.isNotEmpty()) write(changes)
    }

    private fun fields(id: String?, value: DictationDictionary) = mapOf(
        key("dictationSpelling", id) to value.spelling,
        key("builtinsEnabled", id) to value.builtinsEnabled.toString()
    )

    fun current(id: String?) = DictationDictionary(read(key("dictationSpelling", id)).orEmpty(),
        read(key("builtinsEnabled", id)) != "false").forEditing()

    fun edit(id: String?, name: String, value: String) {
        if (name != "dictationSpelling") return
        val edited = current(id).copy(spelling = value)
        // Сохраняем флаг вместе с полями, иначе очистка последней строки
        // в старом профиле при следующем чтении вернёт начальное правило.
        write(fields(id, edited))
    }

    fun signIn(id: String) {
        val guest = current(null)
        if (guest == DictationDictionary("").forEditing()) return
        val merged = guest.merge(current(id), null)
        write(fields(id, merged) + mapOf("dictationSpelling" to null, "builtinsEnabled" to null))
    }

    fun base(id: String) = read(key("dictionaryBase", id))?.let { DictionaryRevision.read(JSONObject(it)) }

    fun accept(id: String, sent: DictationDictionary, saved: DictionaryRevision) {
        // Ответ может прийти уже после следующего ввода текста. Не затираем
        // эту правку, оставляем её отличием от общей базы до следующего цикла.
        val next = current(id).merge(saved.value, sent)
        write(fields(id, next) + (key("dictionaryBase", id) to saved.json().toString()))
    }
}

/** Размер меняет только расшифровку. Системный масштаб, хранение аудио
 * и разрешение автоматической синхронизации остаются на устройстве. */
internal data class CommonPreferences(
    val theme: String = "system",
    val diarize: Boolean = true,
    val exportSpeakers: Boolean = true,
    val exportTimes: Boolean = false,
    val textSize: String = "standard"
) {
    fun json() = obj("theme" to theme, "diarize" to diarize,
        "exportSpeakers" to exportSpeakers, "exportTimes" to exportTimes, "textSize" to textSize)

    // При первом подключении предпочитаем заполненный профиль кабинета.
    // Дальше отправляем только поля, которые меняли с последнего обмена.
    fun patch(base: CommonPreferences?, remote: CommonPreferences, revision: Long): JSONObject {
        val changes = obj("revision" to revision)
        val before = base?.json()
        val current = json()
        val server = remote.json()
        for (key in current.keys()) {
            val value = current.get(key)
            if ((if (before == null) revision == 0L else before.get(key) != value) && server.get(key) != value)
                changes.put(key, value)
        }
        return changes
    }

    // Пользователь мог успеть изменить настройку во время обмена. Результат
    // сервера остаётся базой, поверх него сохраняем новые локальные поля.
    fun afterSync(sent: CommonPreferences, saved: CommonPreferences): CommonPreferences {
        val next = saved.json()
        val before = sent.json()
        val now = json()
        for (key in now.keys()) if (now.get(key) != before.get(key)) next.put(key, now.get(key))
        return read(next)
    }

    companion object {
        fun read(data: JSONObject) = CommonPreferences(data.getString("theme"), data.getBoolean("diarize"),
            data.getBoolean("exportSpeakers"), data.getBoolean("exportTimes"), data.optString("textSize", "standard"))
    }
}
