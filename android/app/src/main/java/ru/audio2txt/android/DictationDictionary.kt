package ru.audio2txt.android

import java.util.Locale
import java.util.regex.Pattern

internal data class DictationDictionary(val hints: String, val spelling: String) {
    val hotwords: String
        get() = hints.lowercase(Locale.ROOT).replace(':', ' ').replace('\u0000', ' ')
            .lineSequence()
            .map { it.trim().split(whitespace).joinToString(" ") }
            .filter { it.isNotEmpty() }.distinct().joinToString("\n")

    fun apply(transcript: Transcript): Transcript {
        val pairs = spelling.lineSequence().mapNotNull { line ->
            val separator = line.indexOfAny(charArrayOf('=', '→'))
            if (separator < 0) return@mapNotNull null
            val source = line.substring(0, separator).trim().split(whitespace).filter(String::isNotEmpty)
            val target = line.substring(separator + 1).trim()
            if (source.isEmpty() || target.isEmpty()) null else source to target
        }.sortedByDescending { (source, _) -> source.joinToString(" ").length }.toList()
        if (pairs.isEmpty() || transcript.cues.isEmpty()) return transcript
        val alternatives = pairs.joinToString("|") { (source, _) ->
            source.joinToString("\\s+", prefix = "(", postfix = ")", transform = Pattern::quote)
        }
        val word = "[\\p{L}\\p{M}\\p{N}_]"
        val text = transcript.cues.joinToString(" ") { it.text }
        val matcher = Pattern.compile("(?<!$word)(?:$alternatives)(?!$word)",
            Pattern.CASE_INSENSITIVE or Pattern.UNICODE_CASE).matcher(text)
        val changes = mutableListOf<Change>()
        while (matcher.find()) {
            val group = (1..pairs.size).first { matcher.start(it) >= 0 }
            changes += Change(matcher.start(), matcher.end(), pairs[group - 1].second)
        }
        if (changes.isEmpty()) return transcript

        // Targets are literal and every match came from the original text.
        // Track the length delta to restore each untouched time boundary.
        val output = StringBuilder(text)
        for (change in changes.asReversed()) output.replace(change.start, change.end, change.target)

        val cues = transcript.cues
        val result = mutableListOf<Cue>()
        var boundary = 0
        var delta = 0
        var nextChange = 0
        var firstCue = 0
        var firstCharacter = 0
        for ((index, cue) in cues.withIndex()) {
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
            result += cues[firstCue].copy(end = cue.end, text = output.substring(firstCharacter, end))
            firstCue = index + 1
            firstCharacter = end + 1
            boundary++
        }
        return transcript.copy(cues = result)
    }

    private data class Change(val start: Int, val end: Int, val target: String)

    private companion object {
        val whitespace = Regex("[\\p{Z}\\s]+")
    }
}
