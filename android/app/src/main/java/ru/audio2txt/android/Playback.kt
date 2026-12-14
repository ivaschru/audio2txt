package ru.audio2txt.android

/**
 * Один экземпляр на один MediaPlayer. Пока палец на шкале или Android ищет
 * нужный кадр, плеер молчит. Намерение пользователя хранится отдельно от
 * isPlaying, потому что после временной паузы isPlaying уже будет false.
 */
internal class Playback(
    private val setPlaying: (Boolean) -> Unit,
    private val seekTo: (Int) -> Unit
) {
    var ready = false
        private set
    var playing = false
        private set
    private var wantsPlay = false
    private var dragging = false
    private var seeking: Int? = null
    private var queued: Int? = null

    // До ответа onSeekComplete currentPosition ещё может указывать
    // на старый кадр. Показываем последнее значение, выбранное на шкале.
    val target: Int? get() = queued ?: seeking

    fun prepared() {
        ready = true
        applyState()
    }

    fun play(at: Int?) {
        wantsPlay = at != null || !wantsPlay
        if (at != null) queued = at
        applyState()
    }

    fun beginSeek() {
        dragging = true
        applyState()
    }

    fun finishSeek(position: Int?) {
        dragging = false
        // Отмена жеста оставляет прежнюю позицию и режим воспроизведения.
        if (position != null) queued = position
        applyState()
    }

    fun seekComplete() {
        seeking = null
        applyState()
    }

    fun completed() {
        playing = false
        wantsPlay = false
    }

    private fun applyState() {
        if (!ready) return
        val shouldPlay = wantsPlay && !dragging && target == null
        if (shouldPlay != playing) {
            setPlaying(shouldPlay)
            playing = shouldPlay
        }
        // У onSeekComplete нет номера запроса. При двух быстрых жестах
        // завершаем первый переход до следующего, чтобы его ответ не
        // запустил звук с промежуточного места.
        if (!dragging && seeking == null) queued?.let { position ->
            queued = null
            seeking = position
            seekTo(position)
        }
    }
}
