package ru.audio2txt.android

import android.content.Intent
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class QueueSmoke {
    @Test fun cancelFailRecoverPreviewAndRestore() = runBlocking {
        // Только отдельный эмулятор с синтетическим WAV и пустой гостевой
        // библиотекой. Нельзя запускать тест на рабочем профиле пользователя.
        assumeTrue(InstrumentationRegistry.getArguments().getString("pilot") == "empty-avd")
        val harness = InstrumentationRegistry.getInstrumentation()
        val app = harness.targetContext.applicationContext as AudioApp
        val fixture = File(app.cacheDir,"dictionary-smoke/check.wav")
        assumeTrue(fixture.isFile && app.canDictate)
        val activity = harness.startActivitySync(Intent(app,MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        try {
            withContext(Dispatchers.Main) {
                withTimeout(10_000) { while (!app.snapshot().getBoolean("ready")) delay(50) }
                assumeTrue(app.snapshot().isNull("account") && app.library.items.isEmpty())
            }
            val rows = List(4) { i ->
                val row = Recording("Проверка ${i+1}",file="original.wav",duration=5300)
                val file = checkNotNull(app.library.audio(row))
                file.parentFile!!.mkdirs()
                if (i==2) file.writeText("Повреждённая запись") else fixture.copyTo(file)
                app.library.add(row)
                row
            }
            withContext(Dispatchers.Main) {
                suspend fun waitUntilIdle() = withTimeout(120_000L) {
                    while (app.processing.busy) delay(100)
                }
                app.open(rows.last().id)
                rows.forEach { app.transcribe(it.id,false) }
                val all = app.snapshot().getJSONObject("localJobs")
                assertEquals(4,all.length())
                app.cancelWork(all.getJSONObject(rows[1].id).getString("ticket"))
                // Отменяем при открытом WebView с уже подготовленным PCM.
                // Немедленная отмена до старта службы не проверяет очистку.
                withTimeout(30_000L) {
                    while (app.processing.exclusive?.work?.label != "Распознавание речи") delay(30)
                }
                assertEquals(rows[0].id,app.processing.exclusive?.work?.row)
                app.cancelWork(all.getJSONObject(rows[0].id).getString("ticket"))
                waitUntilIdle()
                rows.take(3).forEach { assertNull(app.row(it.id).local) }
                val id=rows.last().id
                val good=app.row(id)
                assertFalse(checkNotNull(good.local).cues.isEmpty())
                assertEquals(id,app.selected)
                val edit=app.edit(id,false)
                val doc=checkNotNull(good.readingText(null))
                val changed=doc.copy(cues=doc.cues.map { it.copy(text="Исправлено.") })
                app.save(edit,obj("mode" to "edit","document" to changed.json()))
                // Имитируем прерывание между последним байтом и проверкой
                // SHA-256. Установка должна закончиться без сетевого запроса
                // и продолжить ровно одну расшифровку из этой карточки.
                val tokens = File(app.noBackupFilesDir,"models/gigaam-weight-only-27/tokens.txt")
                val part = File(tokens.path+".part")
                assertTrue(tokens.renameTo(part))
                try {
                    assertFalse(app.canDictate)
                    app.transcribe(id,false,install=true)
                    waitUntilIdle()
                    assertTrue(app.canDictate)
                } finally {
                    if (!tokens.exists()) part.renameTo(tokens)
                }
                assertEquals(changed,app.row(id).local)
                assertNotNull(app.row(id).history(null).preview)
                app.save(app.edit(id,false),obj("mode" to "preview"))
                app.save(app.edit(id,false),obj("mode" to "previous"))
                assertEquals(changed,app.row(id).local)
                assertTrue(app.exporter(id,false).plain.contains("Исправлено."))
            }
        } finally { harness.runOnMainSync { activity.finish() } }
    }
}
