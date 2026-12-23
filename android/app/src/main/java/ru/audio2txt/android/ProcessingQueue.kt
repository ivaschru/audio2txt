package ru.audio2txt.android

import java.util.UUID

data class Work(val label: String, val row: String? = null, val percent: Int = -1,
                val modelDownload: Boolean = false, val queued: Boolean = false) {
    val cancelLabel get() = if (queued) "Убрать из очереди" else if (modelDownload) "Отменить загрузку" else "Остановить"
    fun json(ticket: String? = null) = obj("label" to label,"percent" to percent,"row" to row,
        "cancel" to (ticket != null),"cancelLabel" to cancelLabel,"modelDownload" to modelDownload,"ticket" to ticket)
}

internal class Ticket(var work: Work, val inference: Boolean, val quiet: Boolean,
    val cloudAccount: String?, val run: suspend (Progress) -> Unit) {
    val id: String = UUID.randomUUID().toString()
}

/** Состояние живёт в Application и изменяется на главном потоке.
 * Служба и карточка используют один идентификатор попытки. Поздний
 * прогресс или отмена не могут затронуть повторный запуск той же записи. */
internal class ProcessingQueue {
    private val active = mutableMapOf<String,Ticket>()
    // У ожидающих записей нет своей службы или WebView. Весь хвост
    // защищён от удаления и автоочистки тем же набором rows, что и голова.
    private val waiting = linkedMapOf<String,Ticket>()
    val localRunning get() = exclusive?.let { it.inference && it.work.row != null } == true
    val busy get() = active.isNotEmpty()
    val exclusive get() = active.values.firstOrNull { it.cloudAccount == null }
    val libraryBusy get() = exclusive?.let { it.work.row == null } == true
    val rows get() = (active.values + waiting.values).mapNotNull { it.work.row }.toSet()
    operator fun get(id: String?) = active[id]

    fun start(ticket: Ticket): Boolean {
        if (ticket.work.row in rows) return false
        if (busy) {
            if (ticket.inference && ticket.work.row != null && localRunning) {
                waiting[ticket.id] = ticket
                return true
            }
            if (ticket.cloudAccount == null || exclusive != null) return false
        }
        active[ticket.id] = ticket
        return true
    }

    fun cancelWaiting(id: String) = waiting.remove(id) != null
    fun dropWaiting() = waiting.clear()

    // Одинаковое продвижение после успеха, ошибки и отмены. Запоздалое
    // завершение старой попытки не должно пропускать следующую запись.
    fun finish(ticket: Ticket): Ticket? {
        if (active.remove(ticket.id) == null) return null
        val next = waiting.values.firstOrNull() ?: return null
        waiting.remove(next.id)
        active[next.id] = next
        return next
    }

    fun localProgress() = buildMap {
        exclusive?.takeIf { localRunning }?.let { put(checkNotNull(it.work.row),it.work.json(it.id)) }
        waiting.values.forEachIndexed { index, ticket ->
            val row = checkNotNull(ticket.work.row)
            put(row,Work("В очереди · ${index+1}",row,queued=true).json(ticket.id))
        }
    }

    fun cloudProgress(account: String?) = active.values.filter { account != null && it.cloudAccount == account }
        .associate { checkNotNull(it.work.row) to it.work.json(it.id) }
}
