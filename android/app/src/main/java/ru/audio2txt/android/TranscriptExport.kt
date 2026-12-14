package ru.audio2txt.android

import android.graphics.Color
import android.graphics.Typeface
import android.graphics.pdf.PdfDocument
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.Locale
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import org.json.JSONArray
import org.json.JSONObject

enum class Format(val mime: String) {
    TXT("text/plain"), DOCX("application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
    PDF("application/pdf"), CSV("text/csv"), JSON("application/json"), SRT("application/x-subrip"), VTT("text/vtt")
}

/** One projection for clipboard, sharing and saving a document. The optional
 * time prefix is for prose only. Structured formats always retain timing. */
class TranscriptExport(private val title: String, document: Transcript, speakers: Boolean, private val times: Boolean) {
    private data class Line(val cue: Cue, val speaker: String?) {
        val sentence: String get() = if (speaker == null) cue.text else "$speaker: " + cue.text
    }
    private val lines = document.cues.map { cue ->
        Line(cue, if (speakers) cue.speaker?.let { document.speakers[it] } else null)
    }
    private fun stamp(ms: Long, sep: String = ".") = String.format(Locale.ROOT,
        "%02d:%02d:%02d%s%03d", ms/3600000, ms/60000%60, ms/1000%60, sep, ms%1000)
    val plain get() = lines.joinToString("\n\n",postfix="\n") {
        if (times) "[" + stamp(it.cue.start) + "] " + it.sentence else it.sentence
    }

    private fun cell(s: String): String {
        // A CSV quote alone does not stop spreadsheet formula execution.
        val starts = s.trimStart().firstOrNull()
        val literal = (starts != null && starts in "=+-@") || s.startsWith('\t') || s.startsWith('\n') || s.startsWith('\r')
        return "\"" + (if (literal) "'" else "") + s.replace("\"","\"\"") + "\""
    }
    private fun markup(s: String) = s.replace("&","&amp;").replace("<","&lt;").replace(">","&gt;")
    fun bytes(format: Format): ByteArray = when (format) {
        Format.TXT -> plain.toByteArray()
        Format.CSV -> buildString {
            append("\uFEFFНачало;Конец;Говорящий;Текст\r\n")
            for (line in lines) {
                append(stamp(line.cue.start)).append(';').append(stamp(line.cue.end)).append(';')
                append(cell(line.speaker.orEmpty())).append(';').append(cell(line.cue.text)).append("\r\n")
            }
        }.toByteArray()
        Format.JSON -> obj("title" to title, "cues" to JSONArray(lines.map {
            obj("start_ms" to it.cue.start, "end_ms" to it.cue.end, "speaker" to it.speaker, "text" to it.cue.text)
        })).toString().toByteArray()
        Format.SRT, Format.VTT -> {
            val sep = if (format == Format.SRT) "," else "."
            val prefix = if (format == Format.VTT) "WEBVTT\n\n" else ""
            lines.mapIndexed { i,line ->
                val sentence = markup(line.sentence.lines().filter { it.isNotBlank() }.joinToString("\n"))
                (i+1).toString() + "\n" + stamp(line.cue.start,sep) + " --> " + stamp(line.cue.end,sep) + "\n" + sentence
            }.joinToString("\n\n", prefix=prefix, postfix="\n").toByteArray()
        }
        Format.DOCX -> word()
        Format.PDF -> pdf()
    }

    private fun word(): ByteArray {
        val bytes = ByteArrayOutputStream()
        // The small OOXML package has no external relationships, linked
        // images or remote templates. Preserve whitespace in dictated lines.
        ZipOutputStream(bytes).use { zip ->
            fun part(name: String, body: String) {
                zip.putNextEntry(ZipEntry(name))
                zip.write(("<?xml version=\"1.0\" encoding=\"UTF-8\"?>" + body).toByteArray())
                zip.closeEntry()
            }
            part("[Content_Types].xml", """<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
                <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
                <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>""")
            part("_rels/.rels", """<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>""")
            part("word/document.xml", buildString {
                append("""<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>""")
                plain.lineSequence().forEach { s ->
                    append("""<w:p><w:r><w:t xml:space="preserve">""")
                    append(markup(s.filter { it == '\t' || it >= ' ' }))
                    append("</w:t></w:r></w:p>")
                }
                append("</w:body></w:document>")
            })
        }
        return bytes.toByteArray()
    }

    private fun pdf(): ByteArray {
        val bytes = ByteArrayOutputStream()
        val pdf = PdfDocument()
        try {
            val paint = TextPaint(TextPaint.ANTI_ALIAS_FLAG).apply {
                color = Color.rgb(32,38,35)
                textSize = 12f
            }
            var number = 0
            fun start() = pdf.startPage(PdfDocument.PageInfo.Builder(595,842,++number).create())
            var page = start()
            var y = 44f
            // Use the system shaper for Cyrillic, punctuation and fallback
            // fonts. Split at actual layout line boundaries, even inside a
            // single very long utterance. This avoids clipping continuation.
            fun paragraph(s: String, heading: Boolean) {
                paint.textSize = if (heading) 19f else 12f
                paint.typeface = if (heading) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
                val layout = StaticLayout.Builder.obtain(s,0,s.length,paint,507)
                    .setAlignment(Layout.Alignment.ALIGN_NORMAL).setIncludePad(false)
                    .setLineSpacing(3f,1f).build()
                var first = 0
                while (first < layout.lineCount) {
                    if (y + layout.getLineBottom(first) - layout.getLineTop(first) > 798) {
                        pdf.finishPage(page)
                        page = start()
                        y = 44f
                    }
                    val top = layout.getLineTop(first)
                    var last = first
                    while (last+1 < layout.lineCount && y + layout.getLineBottom(last+1) - top <= 798) last++
                    val height = layout.getLineBottom(last) - top
                    page.canvas.apply {
                        save()
                        clipRect(44f,y,551f,y+height)
                        translate(44f,y-top)
                        layout.draw(this)
                        restore()
                    }
                    first = last+1
                    y += height
                }
                y += if (heading) 16 else 9
            }
            paragraph(title,true)
            for (row in lines) paragraph((if (times) "[" + stamp(row.cue.start) + "] " else "") + row.sentence,false)
            pdf.finishPage(page)
            pdf.writeTo(bytes)
        } finally {
            pdf.close()
        }
        return bytes.toByteArray()
    }

    fun prepare(cache: File, format: Format): File {
        // Each chooser gets its own URI even if two recordings share a
        // title. Sanitize just the filename; preserve the document text.
        val dir = File(cache,"exports/" + UUID.randomUUID()).apply { mkdirs() }
        val base = exportFileStem(title, "Расшифровка")
        return File(dir, base + "." + format.name.lowercase()).apply { writeBytes(bytes(format)) }
    }
}

internal fun exportFileStem(title: String, fallback: String): String {
    val safe = title.replace(Regex("""[/\\:\p{Cntrl}]"""), " ").trim(' ', '.')
    return safe.take(60).trimEnd { it.isHighSurrogate() }.ifEmpty { fallback }
}
