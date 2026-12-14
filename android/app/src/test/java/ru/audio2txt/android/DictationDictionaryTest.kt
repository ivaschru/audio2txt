package ru.audio2txt.android

import org.junit.Assert.assertEquals
import org.junit.Test

class DictationDictionaryTest {
    @Test fun appliesTheLongestPhraseAcrossCuesWithoutCascading() {
        val document = Transcript(emptyMap(), listOf(
            Cue(0, 1000, null, "Открой «пул"), Cue(1100, 2000, null, "РЕКВЕСТ»."),
            Cue(2200, 3000, null, "Кот, котик.")
        ))
        val dictionary = DictationDictionary("Трелио\n трелио\n ГИГААМ : ",
            "пул = пулл\nпул реквест = pull request\npull request = каскад\nкот = \$1")
        assertEquals("трелио\nгигаам", dictionary.hotwords)
        assertEquals(listOf(Cue(0, 2000, null, "Открой «pull request»."),
            Cue(2200, 3000, null, "\$1, котик.")), dictionary.apply(document).cues)
    }
}
