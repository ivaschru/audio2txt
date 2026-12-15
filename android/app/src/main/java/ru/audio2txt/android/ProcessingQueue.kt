package ru.audio2txt.android

import java.util.UUID

data class Work(val label: String, val row: String? = null, val percent: Int = -1,
                val modelDownload: Boolean = false) {
    val cancelLabel get() = if (modelDownload) "Отменить загрузку" else "Остановить"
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
    private val offers = mutableMapOf<String,Offer>()
    val busy get() = active.isNotEmpty()
    val exclusive get() = active.values.firstOrNull { it.cloudAccount == null }
    val libraryBusy get() = exclusive?.let { it.work.row == null } == true
    val rows get() = active.values.mapNotNull { it.work.row }.toSet()
    operator fun get(id: String?) = active[id]

    fun start(ticket: Ticket): Boolean {
        // Локальные операции и синхронизация по-прежнему эксклюзивны.
        // В облако параллельно уходят только разные записи. Резервируем
        // строку до запуска службы, пока у загрузки ещё нет серверного ID.
        if (busy && (ticket.cloudAccount == null || exclusive != null ||
                active.values.any { it.work.row == ticket.work.row })) return false
        active[ticket.id] = ticket
        return true
    }

    fun finish(ticket: Ticket) { active.remove(ticket.id) }

    fun cloudProgress(account: String?) = active.values.filter { account != null && it.cloudAccount == account }
        .associate { checkNotNull(it.work.row) to it.work.json(it.id) }

    // Две цены могут прийти в любом порядке. В WebView уходит только
    // одноразовый идентификатор предложения, сумма и ID открытой записи.
    // Действующую цену и серверное задание проверяет Sync.transcribe.
    class Offer(val price: Price) {
        val token = UUID.randomUUID().toString()
        fun json() = obj("row" to price.row,"kopecks" to price.kopecks,"token" to token)
    }
    fun offer(price: Price) { offers[price.row] = Offer(price) }
    fun price(row: Recording, account: String?) = offers[row.id]?.takeIf {
        it.price.account == account && it.price.job == row.jobs[account]
    }
    fun dismiss(row: String, token: String) {
        if (offers[row]?.token == token) offers.remove(row)
    }
    fun clearPrices() = offers.clear()
}
