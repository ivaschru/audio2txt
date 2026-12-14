package ru.audio2txt.android

import org.junit.Assert.assertEquals
import org.junit.Test

class DictationDictionaryTest {
    @Test fun builtinsMatchWholeWordsOnlyAndNeverOverridePersonalRulesOrCascade() {
        val document = Transcript(emptyMap(), listOf(
            Cue(0, 1000, null, "ФИПО, «Фипо» и фипо! Фипотест фипо2 дофипо фипо_а.")
        ))
        val dictionary = DictationDictionary("", "")
        val expected = "Fippo, «Fippo» и Fippo! Фипотест фипо2 дофипо фипо_а."
        assertEquals(expected, dictionary.apply(document, false).cues.single().text)
        assertEquals(expected, dictionary.copy(spelling = "Fippo = повтор").apply(document, true).cues.single().text)
        assertEquals(document, dictionary.copy(builtinsEnabled = false).apply(document, false))
        val personal = dictionary.copy(spelling = "фипо = Моё")
        for (enabled in listOf(true, false)) {
            assertEquals("Моё, «Моё» и Моё! Фипотест фипо2 дофипо фипо_а.",
                personal.copy(builtinsEnabled = enabled).apply(document, true).cues.single().text)
        }
    }

    @Test fun appliesTheLongestPhraseAcrossCuesWithoutCascading() {
        val document = Transcript(emptyMap(), listOf(
            Cue(0, 1000, null, "Открой «пул"), Cue(1100, 2000, null, "РЕКВЕСТ»."),
            Cue(2200, 3000, null, "Кот, котик.")
        ))
        val dictionary = DictationDictionary("Трелио\n трелио\n ГИГААМ : ",
            "пул = пулл\nпул реквест = pull request\npull request = каскад\nкот = \$1")
        assertEquals("трелио\nгигаам", dictionary.hotwords)
        assertEquals(listOf(Cue(0, 2000, null, "Открой «pull request»."),
            Cue(2200, 3000, null, "\$1, котик.")), dictionary.apply(document, diarized = false).cues)
    }

    @Test fun replacementsKeepSpeakerBoundariesAndTheFullTimeInterval() {
        val document = Transcript(mapOf("a" to "Анна", "b" to "Борис"), listOf(
            Cue(0, 2500, "a", "Открой пул"), Cue(1400, 1900, "a", "реквест."),
            Cue(3000, 4000, "a", "пул"), Cue(4000, 5000, "b", "реквест"),
            Cue(5100, 6100, "b", "Поставь задачу ФИПО."), Cue(6200, 7200, null, "пул"),
            Cue(7200, 8200, "b", "реквест")
        ))
        val dictionary = DictationDictionary("", "пул реквест = pull request\nфипо = Fippo\nFippo = повтор")
        assertEquals(document.copy(cues = listOf(
            Cue(0, 2500, "a", "Открой pull request."),
            Cue(3000, 4000, "a", "пул"), Cue(4000, 5000, "b", "реквест"),
            Cue(5100, 6100, "b", "Поставь задачу Fippo."), Cue(6200, 7200, null, "пул"),
            Cue(7200, 8200, "b", "реквест")
        )), dictionary.apply(document, diarized = true))
    }

    @Test fun unknownVoicesAndAlreadyCorrectPhrasesDoNotLoseTimecodes() {
        val dictionary = DictationDictionary("", "пул реквест = pull request\npull request = pull request")
        val document = Transcript(emptyMap(), listOf(
            Cue(0, 1000, null, "пул"), Cue(1100, 2000, null, "реквест"),
            Cue(2400, 3500, "a", "pull"), Cue(3500, 4000, "a", "request")
        ))
        assertEquals(document, dictionary.apply(document, diarized = true))
    }
}
