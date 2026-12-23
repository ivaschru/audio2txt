package ru.audio2txt.android

/** У движка есть точные границы этапов, но их цена зависит от устройства.
 * Корректируем оценку по времени предыдущих успешных запусков того же режима.
 * Первая запись использует показания движка. Ни долгий прогон, ни скачок
 * системных часов не могут завершить шкалу до сохранения документа. */
internal class LocalProgress(private val speakers: Boolean, private val duration: Long,
    private val speed: Float, private val report: Progress,
    private val now: () -> Long = { System.nanoTime()/1_000_000L }) {
    private val start = now()
    private var last = 0
    fun progress(label: String, percent: Int) {
        val estimate = duration*speed
        val timed = if (estimate > 0) ((now()-start)*100/estimate).toInt().coerceIn(0,99) else percent
        // Фактический результат прохода важнее прогноза, особенно при
        // разделении голосов, где длина наложений заранее неизвестна.
        val weight = if (speakers) 4 else 3
        last = ((weight*percent+timed)/(weight+1)).coerceIn(last,99)
        report(label,last)
    }
    fun finish(actualDuration: Long): Float? {
        report("Готово",100)
        if (actualDuration <= 0) return null
        val measured = (now()-start).toFloat()/actualDuration
        return if (speed>0) (speed*3+measured)/4 else measured
    }
}
