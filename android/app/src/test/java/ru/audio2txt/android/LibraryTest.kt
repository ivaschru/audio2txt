package ru.audio2txt.android

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.zip.ZipInputStream
import javax.xml.parsers.DocumentBuilderFactory
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class LibraryTest {
    @get:Rule val temp = TemporaryFolder()
    private val doc = Transcript(mapOf("1" to "Анна"), listOf(
        Cue(90, 1970, "1", "Привет & <мир>"), Cue(1670, 3720005, null, "=HYPERLINK(\"тест\")")))
    private fun open() = Library(temp.root).apply { load() }

    @Test fun killedDuringCapture() {
        val row = Recording("Запись", file="audio.wav")
        val audio = open().beginCapture(row)
        audio.writeBytes(ByteArray(44 + 32000 + 1))
        val recovered = open()
        assertEquals(1000L,recovered.require(row.id).duration)
        assertEquals(32044L, audio.length())
        val header = ByteBuffer.wrap(audio.readBytes()).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(32000,header.getInt(40))
        assertEquals(16000,header.getInt(24))
        assertEquals(1,open().items.size)
    }

    @Test fun storageAndTrash() {
        val clock = Library.DAY * 50
        val row = Recording("Интервью",file="sound.wav",created=1)
        val db = open()
        val path = db.audio(row)!!
        path.parentFile!!.mkdirs()
        path.writeText("audio")
        db.add(row)
        db.maintenance(7,emptySet(),clock)
        assertTrue(path.exists())
        db.change(row.id) { it.copy(local=doc,saved=clock) }
        db.maintenance(0,emptySet(),clock+9*Library.DAY)
        db.maintenance(7,setOf(row.id),clock+9*Library.DAY)
        db.maintenance(7,emptySet(),clock+7*Library.DAY-1)
        assertTrue(path.exists())
        db.maintenance(7,emptySet(),clock+7*Library.DAY)
        assertFalse(path.exists())
        assertEquals(doc,open().require(row.id).local)
        db.change(row.id) { it.copy(deleted=clock) }
        db.maintenance(7,emptySet(),clock+7*Library.DAY-1)
        db.change(row.id) { it.copy(deleted=null) }
        assertNull(open().require(row.id).deleted)
        db.change(row.id) { it.copy(deleted=clock) }
        db.maintenance(7,emptySet(),clock+7*Library.DAY)
        assertTrue(open().items.isEmpty())
    }

    @Test fun accountSeparationAndIndependentVersions() {
        val copy = CabinetCopy("remote",3,true,doc)
        val row = Recording("Встреча",cabinet=mapOf("a" to copy),jobs=mapOf("a" to "secretJob"),
            suppressed=setOf("c"))
        open().add(row)
        assertEquals(row, open().require(row.id))
        assertFalse(row.view("b",true).toString().contains("Привет"))
        assertFalse(row.view(null,true).getBoolean("cloud"))
        assertFalse(row.view("a",true).toString().contains("secretJob"))
        assertFalse(row.copy(owner="a").visible("b"))
        val local = doc.copy(speakers=mapOf("1" to "Пётр"))
        val different = row.copy(local=local)
        assertEquals(local,different.text("a"))
        assertEquals(doc,different.text("a",true))
        assertEquals(local,different.text("b",true))
    }

    @Test fun exports() {
        val writer = TranscriptExport("Отчёт",doc,true,true)
        fun text(format: Format) = writer.bytes(format).decodeToString()
        assertTrue(text(Format.TXT).startsWith("[00:00:00.090] Анна: Привет & <мир>"))
        assertTrue(text(Format.SRT).contains("00:00:01,670 --> 01:02:00,005"))
        assertTrue(text(Format.VTT).contains("Анна: Привет &amp; &lt;мир&gt;"))
        assertTrue(text(Format.CSV).contains("\"'=HYPERLINK(\"\"тест\"\")\""))
        val cues = JSONObject(text(Format.JSON)).getJSONArray("cues")
        assertTrue(cues.getJSONObject(1).isNull("speaker"))
        assertEquals("Анна",cues.getJSONObject(0).getString("speaker"))
        val plain = TranscriptExport("",doc,false,false)
        assertTrue(plain.plain.startsWith("Привет"))
        assertTrue(plain.bytes(Format.SRT).decodeToString().startsWith("1\n00:00:00,090"))
        val parts = mutableSetOf<String>()
        ZipInputStream(writer.bytes(Format.DOCX).inputStream()).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                parts += entry.name
                DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(zip.readBytes().inputStream())
            }
        }
        assertTrue("word/document.xml" in parts)
    }
}
