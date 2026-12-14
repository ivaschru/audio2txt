package ru.audio2txt.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DictionarySmoke {
    @Test fun recognizesHintsThroughThePackagedEngine() = runBlocking {
        // A separate QA harness supplies a synthetic phrase and the four
        // verified model files. Keep these out of the APK and user library.
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val fixture = File(app.cacheDir, "dictionary-smoke")
        val audio = File(fixture, "trelio.wav")
        val models = Models(File(fixture, "model"))
        assumeTrue(audio.isFile && models.ready(false))
        val dictionary = DictationDictionary("Трелио", "трелио = Трелио")
        val engine = LocalEngine(app, models)
        // Одна и та же запись проходит как диктовка и как обычный файл.
        // Если тестовый комплект включает Nemotron, проверяем и разделение.
        suspend fun checkText(speakers: Boolean, dictation: Boolean) {
            val result = engine.run(audio, speakers, dictation, dictionary) { _, _ -> }
            val text = result.document.cues.joinToString(" ") { it.text }
            assertTrue("Подсказка не сработала: $text", Regex("\\bТрелио\\b").containsMatchIn(text))
        }
        checkText(false, true)
        checkText(false, false)
        if (models.ready(true)) checkText(true, false)
    }
}
