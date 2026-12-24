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
    @Test fun smartFormatting() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as AudioApp
        val models = Models(File(app.noBackupFilesDir,"models"))
        if (models.editorFile == null) {
            org.junit.Assert.assertEquals("исходный текст",app.formatPhrase("исходный текст"))
        }
        assumeTrue("Для проверки оформления скачайте модель в настройках диктовки", models.editorFile != null)
        // Обычная фраза требует нейросети. Без неё один тест списков мог
        // бы пройти на одних правилах даже при сломанном ABI библиотеки.
        org.junit.Assert.assertEquals("Напиши мне завтра, если будет время.",
            app.formatPhrase("напиши мне завтра если будет время"))
        org.junit.Assert.assertEquals("Список покупок:\n1. Стол.\n2. Стул.",
            app.formatPhrase("Список покупок. Первое — стол. Второе — стул."))
    }

    @Test fun voiceInputAndLocalTranscriptionDoNotRequireAnAccount() = runBlocking {
        // Отдельная синтетическая фраза проходит и через путь IME без
        // файловой записи, и через обычный движок.
        val app = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as AudioApp
        val fixture = File(app.cacheDir,"dictionary-smoke")
        val audio = File(fixture,"check.wav")
        val models = Models(File(fixture,"model"))
        assumeTrue(audio.isFile && models.ready(true))
        val before = app.library.items
        val engine = LocalEngine(app,models)
        val dictionary = DictationDictionary("диктовки = ДИКТОВКИ")
        val text = engine.dictate(audio.readBytes(),dictionary)
        assertTrue("Диктовка и замены",text.contains("ДИКТОВКИ"))
        assertTrue("Диктовка не создаёт запись",before === app.library.items)
        val result = engine.run(audio,true,false,dictionary) { _,_ -> }
        assertTrue("Нет реплик",result.document.cues.isNotEmpty())
        assertTrue("Нет времени",result.duration > 0)
    }

    @Test fun appliesSpellingThroughThePackagedEngine() = runBlocking {
        // A separate QA harness supplies a synthetic phrase and the four
        // verified model files. Keep these out of the APK and user library.
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val fixture = File(app.cacheDir, "dictionary-smoke")
        val audio = File(fixture, "trelio.wav")
        val models = Models(File(fixture, "model"))
        assumeTrue(audio.isFile && models.ready(false))
        val raw = DictationDictionary("", false)
        val engine = LocalEngine(app, models)
        // Одна и та же запись проходит как диктовка и как обычный файл.
        // Если тестовый комплект включает Nemotron, проверяем и разделение.
        suspend fun checkText(speakers: Boolean, dictation: Boolean) {
            // Сначала берём реальное слово модели для этой записи.
            // Проверяем применение правила независимо от варианта транскрипции.
            val original = engine.run(audio, speakers, dictation, raw) { _, _ -> }
            val word = Regex("[А-Яа-яЁё]+").find(original.document.cues.joinToString(" ") { it.text })!!.value
            val dictionary = raw.copy(spelling = "$word = TestWord")
            val result = engine.run(audio, speakers, dictation, dictionary) { _, _ -> }
            assertTrue(result.document.cues.any { "TestWord" in it.text })
        }
        checkText(false, true)
        checkText(false, false)
        if (models.ready(true)) checkText(true, false)
    }
}
