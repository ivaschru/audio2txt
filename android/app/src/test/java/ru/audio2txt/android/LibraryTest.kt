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

    @Test fun recoverInterleavedMeeting() {
        val row = Recording("Встреча", file="meeting.wav")
        val audio = open().beginCapture(row)
        // Прерывание посреди кадра не должно сдвигать системную дорожку.
        audio.writeBytes(ByteArray(Wave.MEETING_HEADER + 64000 + 3))
        val recovered = open().require(row.id)
        assertEquals(1000L, recovered.duration)
        assertEquals(64060L, audio.length())
        val header = audio.readBytes()
        assertEquals("mic+sys1data", String(header,44,12))
        assertEquals(2, ByteBuffer.wrap(header).order(ByteOrder.LITTLE_ENDIAN).getShort(22).toInt())
    }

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

    @Test fun sameParagraphOnScreenAndInExports() {
        val raw = Transcript(mapOf("a" to "Анна"), listOf(
            Cue(0,15000,"a"," Говорили с "), Cue(15040,21000,"a"," ним вчера. ")))
        val row = Recording("Тест",local=raw)
        val doc = row.readingText(null)!!
        assertEquals(listOf(Cue(0,21000,"a","Говорили с ним вчера.")),doc.cues)
        assertEquals(doc,Transcript.read(row.view(null,true).getJSONObject("document")))
        assertEquals(raw,Recording.read(row.json()).local)
        val writer = TranscriptExport(row.title,doc,true,true)
        fun text(format: Format) = writer.bytes(format).decodeToString()
        assertEquals("[00:00:00.000] Анна: Говорили с ним вчера.\n",text(Format.TXT))
        assertTrue(text(Format.CSV).contains("00:00:00.000;00:00:21.000;"))
        assertEquals(1,JSONObject(text(Format.JSON)).getJSONArray("cues").length())
        assertEquals("1\n00:00:00,000 --> 00:00:21,000\nАнна: Говорили с ним вчера.\n",text(Format.SRT))
        assertEquals("WEBVTT\n\n1\n00:00:00.000 --> 00:00:21.000\nАнна: Говорили с ним вчера.\n",text(Format.VTT))

        // Ручное разделение в кабинете остаётся отдельной версией текста.
        val edited = CabinetCopy("job",1,false,raw)
        val both = row.copy(cabinet=mapOf("user" to edited))
        val view = both.view("user",true)
        assertEquals(doc,Transcript.read(view.getJSONObject("document")))
        assertEquals(raw,Transcript.read(view.getJSONObject("alternative")))
        assertEquals(raw,both.readingText("user",true))
        assertEquals(raw,both.copy(local=null).readingText("user"))
        assertEquals(doc,both.copy(cabinet=mapOf("user" to edited.copy(version=0,documentVersion=0))).readingText("user",true))
        assertEquals(raw,Recording.read(row.copy(localEdited=true).json()).readingText(null))
    }

    @Test fun lonePrepositionInsideAnUneditedMonologueKeepsOneParagraph() {
        val left = Cue(1680,2960,"a","Поставь задачу")
        val prep = Cue(3560,3600,null,"в")
        val right = Cue(4160,4760,"a","Fippo.")
        val raw = Transcript(mapOf("a" to "Анна", "unused" to "Борис"),listOf(left,prep,right))
        val expected = raw.copy(cues=listOf(Cue(1680,4760,"a","Поставь задачу в Fippo.")))
        val machine = CabinetCopy("job",0,false,raw)
        val row = Recording("Тест",local=raw,cabinet=mapOf("user" to machine))
        assertEquals(expected,row.readingText(null))
        assertEquals(expected,row.readingText("user",true))
        assertEquals(raw,row.text("user",true))
        assertEquals(raw,row.copy(localEdited=true).readingText(null))
        val edited = machine.copy(documentVersion=1)
        assertEquals(raw,row.copy(cabinet=mapOf("user" to edited)).readingText("user",true))
        val boundary = raw.copy(cues=listOf(left,prep.copy(text="ЧЕРЕЗ"),right.copy(start=5960,end=6500)))
        assertEquals("Поставь задачу ЧЕРЕЗ Fippo.",boundary.paragraphs().cues.single().text)

        fun unchanged(vararg parts: Cue) {
            val separate = raw.copy(cues=parts.toList())
            assertEquals(separate,separate.paragraphs())
        }
        unchanged(left,prep,right,Cue(5100,5500,"b","Да."))
        unchanged(left,prep,right.copy(speaker="b"))
        unchanged(left.copy(text="«Поставь задачу!»"),prep,right)
        unchanged(left,prep.copy(text="да"),right)
        unchanged(left,prep.copy(text="в."),right)
        unchanged(left,prep,prep.copy(start=3650,end=3700),right)
        unchanged(left,prep.copy(start=2959),right)
        unchanged(left,prep.copy(end=4161),right)
        unchanged(left,prep,right.copy(start=5961,end=6500))
        unchanged(left,prep)
        unchanged(prep,right)
        unchanged(left.copy(speaker=null),prep,right.copy(speaker=null))
    }

    @Test fun shortMissingTurnInsideDialogue() {
        val first = Cue(0,1000,"b","Пример?")
        val left = Cue(2830560,2845380,"a","Слово как")
        val word = Cue(2845500,2845540,null,"бы")
        val right = Cue(2845940,2890340,"a","пропало.")
        val raw = Transcript(mapOf("a" to "Имя", "b" to "Имя"),listOf(first,left,word,right))
        assertEquals(listOf(first,Cue(left.start,right.end,"a","Слово как бы пропало.")),raw.paragraphs().cues)
        assertEquals(raw,Recording("Тест",local=raw,localEdited=true).readingText(null))
        for (answer in listOf("Угу,", "Нет", "Да", "Что?", "бы.")) {
            val response = raw.copy(cues=listOf(left,word.copy(text=answer),right))
            assertEquals(response,response.paragraphs())
        }
        val amount = raw.copy(cues=listOf(left.copy(text="Всего 18",end=word.start-480),
            word.copy(text="000"),right.copy(start=word.end+600,text="рублей.")))
        assertEquals("Всего 18 000 рублей.",amount.paragraphs().cues.single().text)
        val reply = raw.copy(cues=listOf(left,word.copy(text="Давай тогда."),right.copy(text="Хорошо.")))
        assertEquals(reply,reply.paragraphs())
        val overlap = raw.copy(cues=listOf(first.copy(end=word.start+1),left,word,right))
        assertEquals(overlap,overlap.paragraphs())
        val stop = raw.copy(cues=listOf(left,word.copy(text="бы."),right.copy(text="Далее.")))
        assertEquals(listOf("Слово как бы.", "Далее."),stop.paragraphs().cues.map { it.text })
    }

    @Test fun missingSpeakerAtStartOfNextSentence() {
        val left = Cue(5000,16160,"a","«Договорились.»")
        val word = Cue(16600,16640,null,"Вот")
        val right = Cue(16760,20840,"a","прямо здесь.")
        val reply = Cue(21000,21320,"b","Угу,")
        val raw = Transcript(emptyMap(),listOf(left,word,right,reply))
        assertEquals(listOf(left,Cue(16600,20840,"a","Вот прямо здесь."),reply),raw.paragraphs().cues)
        assertEquals(raw,Recording("Тест",local=raw,localEdited=true).readingText(null))
        val alternate = raw.copy(cues=listOf(left,word.copy(text="Тогда"),right))
        assertEquals("Тогда прямо здесь.",alternate.paragraphs().cues.last().text)
        for (cues in listOf(
            listOf(left,word.copy(text="Угу"),right),
            listOf(left,word.copy(speaker="b"),right),
            listOf(left,word,right.copy(start=16841)),
            listOf(Cue(0,word.start+1,"b","Другой голос."),left,word,right)
        )) {
            assertEquals(cues,raw.copy(cues=cues).paragraphs().cues)
        }
    }

    @Test fun paragraphBoundariesRespectTimingSpeakerIdentityAndPunctuation() {
        val raw = Transcript(mapOf("a" to "Анна", "b" to "Анна"), listOf(
            Cue(0,100,"a","Начало"), Cue(3100,3200,"a","продолжение"),
            Cue(6201,6300,"a","Пауза"), Cue(6300,6500,"b","Другой"),
            Cue(6500,6600,null,"Без"), Cue(6600,6700,null,"метки"),
            Cue(6700,6800,"a","«Готово!» "), Cue(6800,6900,"a","Да?"),
            Cue(6900,7000,"a","Да…"), Cue(7000,7100,"a","Конец."), Cue(7100,7200,"a","Дальше")))
        assertEquals(listOf("Начало продолжение","Пауза","Другой","Без","метки",
            "«Готово!»","Да?","Да…","Конец.","Дальше"),raw.paragraphs().cues.map { it.text })
        val nested = raw.copy(cues=listOf(Cue(0,10000,"a","Один"),Cue(1000,2000,"a","два"),
            Cue(6000,8000,"a","Три")))
        assertEquals(listOf(Cue(0,10000,"a","Один два"),Cue(6000,8000,"a","Три")),nested.paragraphs().cues)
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
