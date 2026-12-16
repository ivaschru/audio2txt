package ru.audio2txt.android

import java.util.Locale
import java.util.regex.Pattern

internal data class DictationDictionary(
    val hints: String, val spelling: String, val builtinsEnabled: Boolean = true
) {
    val hotwords: String
        get() = hints.lowercase(Locale.ROOT).replace(':', ' ').replace('\u0000', ' ')
            .lineSequence()
            .map { it.trim().split(whitespace).joinToString(" ") }
            .filter { it.isNotEmpty() }.distinct().joinToString("\n")

    // Только редактируемый профиль получает явную строку. Снимки уже
    // начатых заданий сохраняют старый флаг и прежние правила обработки.
    fun forEditing(): DictationDictionary {
        if (!builtinsEnabled) return this
        val custom = rules().any { (source, _) -> source.singleOrNull()?.equals("фипо", ignoreCase = true) == true }
        val text = when {
            custom -> spelling
            spelling.isEmpty() -> "фипо = Fippo"
            else -> spelling + "\nфипо = Fippo"
        }
        return copy(spelling = text, builtinsEnabled = false)
    }

    private fun rules() = spelling.lineSequence().mapNotNull { line ->
            val separator = line.indexOfAny(charArrayOf('=', '→'))
            if (separator < 0) return@mapNotNull null
            val source = line.substring(0, separator).trim().split(whitespace).filter(String::isNotEmpty)
            val target = line.substring(separator + 1).trim()
            if (source.isEmpty() || target.isEmpty()) null else source to target
        }

    fun apply(transcript: Transcript, diarized: Boolean): Transcript {
        val pairs = rules().sortedByDescending { (source, _) -> source.joinToString(" ").length }.toMutableList()
        // Встроенную замену ставим последней в том же шаблоне. Так при
        // совпадении первым сработает личное правило, а его результат
        // не станет входом следующей замены. Подсказки Sherpa не меняем.
        if (builtinsEnabled) pairs += listOf("фипо") to "Fippo"
        if (pairs.isEmpty() || transcript.cues.isEmpty()) return transcript
        val alternatives = pairs.joinToString("|") { (source, _) ->
            source.joinToString("\\s+", prefix = "(", postfix = ")", transform = Pattern::quote)
        }
        val word = "[\\p{L}\\p{M}\\p{N}_]"
        val pattern = Pattern.compile("(?<!$word)(?:$alternatives)(?!$word)",
            Pattern.CASE_INSENSITIVE or Pattern.UNICODE_CASE)
        val targets = pairs.map { it.second }
        // Границы блоков модели могут разрезать одну фразу. Менять текст
        // сразу у двух говорящих нельзя, иначе реплика второго исчезнет.
        // Когда разделение выключено, все блоки идут с пустой меткой.
        val cues = transcript.cues
        val result = mutableListOf<Cue>()
        var first = 0
        while (first < cues.size) {
            var next = first + 1
            val speaker = cues[first].speaker
            // При разделении две соседние пустые метки могут относиться
            // к разным людям, даже когда движок не узнал ни одного голоса.
            if (!diarized || !speaker.isNullOrBlank()) {
                while (next < cues.size && cues[next].speaker == speaker) next++
            }
            result += replace(cues.subList(first, next), pattern, targets)
            first = next
        }
        return transcript.copy(cues = result)
    }

    private fun replace(cues: List<Cue>, pattern: Pattern, targets: List<String>): List<Cue> {
        val text = cues.joinToString(" ") { it.text }
        val matcher = pattern.matcher(text)
        val changes = mutableListOf<Change>()
        while (matcher.find()) {
            val group = (1..targets.size).first { matcher.start(it) >= 0 }
            val target = targets[group - 1]
            // Правильное написание уже в тексте. Такое совпадение не
            // требует склейки и должно оставить оба таймкода на месте.
            if (matcher.group() != target) changes += Change(matcher.start(), matcher.end(), target)
        }
        if (changes.isEmpty()) return cues

        // Единственный проход по исходному тексту. Так замены не образуют
        // цепочку и не приходится сдвигать хвост длинной записи после каждой.
        val output = StringBuilder(text.length)
        var copied = 0
        for (change in changes) {
            output.append(text, copied, change.start).append(change.target)
            copied = change.end
        }
        output.append(text, copied, text.length)
        val result = mutableListOf<Cue>()
        var boundary = 0
        var delta = 0
        var nextChange = 0
        var firstCue = 0
        var firstCharacter = 0
        var latestEnd = 0L
        for ((index, cue) in cues.withIndex()) {
            latestEnd = if (index == firstCue) cue.end else maxOf(latestEnd, cue.end)
            boundary += cue.text.length
            while (nextChange < changes.size && changes[nextChange].end <= boundary) {
                val change = changes[nextChange++]
                delta += change.target.length - (change.end - change.start)
            }
            if (nextChange < changes.size && changes[nextChange].start <= boundary) {
                // The separator falls inside a matched phrase. Its full
                // replacement belongs to one cue with the combined timing.
                boundary++
                continue
            }
            val end = boundary + delta
            result += cues[firstCue].copy(end = latestEnd, text = output.substring(firstCharacter, end))
            firstCue = index + 1
            firstCharacter = end + 1
            boundary++
        }
        return result
    }

    private data class Change(val start: Int, val end: Int, val target: String)

    private companion object {
        val whitespace = Regex("[\\p{Z}\\s]+")
    }
}
