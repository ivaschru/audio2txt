import AppKit
import CoreText

enum ExportFormat: String, CaseIterable {
    case txt, docx, pdf, csv, json, srt, vtt
}

struct TranscriptExport: Sendable {
    private struct Row: Sendable {
        let start: Int
        let end: Int
        let speaker: String?
        let text: String

        var sentence: String {
            speaker.map { "\($0): \(text)" } ?? text
        }
    }

    let title: String
    private let rows: [Row]
    private let includeTimes: Bool

    init(_ transcript: Transcript, title: String, includeSpeakers: Bool, includeTimes: Bool) {
        self.title = title
        self.includeTimes = includeTimes
        // Snapshot the visible version when the user chooses export, so a sync
        // or a new selection while the save panel is open cannot change it.
        rows = transcript.joinedCues.map { cue in
            let speaker = includeSpeakers ? cue.speaker.flatMap { transcript.speakers[$0] } : nil
            return Row(start: cue.start, end: cue.end, speaker: speaker, text: cue.text)
        }
    }

    // Панель сохранения и буфер обмена получают одно и то же имя из
    // снимка записи. В самом документе сохраняем исходный заголовок.
    func fileName(for format: ExportFormat) -> String {
        let name = title.components(separatedBy: CharacterSet(charactersIn: "/:").union(.newlines))
            .joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let base = name.isEmpty ? "Расшифровка" : name
        return "\(base).\(format.rawValue)"
    }

    var plainText: String {
        rows.map {
            includeTimes ? "[\(Self.timestamp($0.start))] \($0.sentence)" : $0.sentence
        }.joined(separator: "\n\n") + "\n"
    }

    func data(for format: ExportFormat) throws -> Data {
        switch format {
        case .txt: return Data(plainText.utf8)
        case .csv: return csv()
        case .json: return try json()
        case .srt, .vtt: return subtitles(format)
        case .docx:
            let document = NSAttributedString(string: plainText, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            return try document.data(from: NSRange(location: 0, length: document.length),
                                     documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        case .pdf: return try pdf()
        }
    }

    private static func timestamp(_ ms: Int, separator: String = ".") -> String {
        let seconds = ms / 1_000
        return String(format: "%02d:%02d:%02d%@%03d",
                      seconds / 3_600, seconds / 60 % 60, seconds % 60, separator, ms % 1_000)
    }

    private func csv() -> Data {
        func cell(_ value: String) -> String {
            // Excel interprets formulas even in a quoted cell. Treat formula-like
            // lines and speaker names as literal text, as in the web editor.
            let first = value.drop(while: \.isWhitespace).first
            let prefix = value.hasPrefix("\t") || value.hasPrefix("\r") || value.hasPrefix("\n")
                || first.map { "=+-@".contains($0) } == true ? "'" : ""
            return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        // Russian Excel expects a UTF-8 BOM and semicolon separators. Timing
        // stays in its own columns, independent of the text timestamps toggle.
        var contents = "\u{FEFF}Начало;Конец;Говорящий;Текст\r\n"
        for row in rows {
            contents += [Self.timestamp(row.start), Self.timestamp(row.end), cell(row.speaker ?? ""), cell(row.text)]
                .joined(separator: ";") + "\r\n"
        }
        return Data(contents.utf8)
    }

    private func json() throws -> Data {
        let cues: [[String: Any]] = rows.map {
            ["start_ms": $0.start, "end_ms": $0.end, "speaker": $0.speaker as Any? ?? NSNull(), "text": $0.text]
        }
        return try JSONSerialization.data(withJSONObject: ["title": title, "cues": cues], options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func subtitles(_ format: ExportFormat) -> Data {
        let separator = format == .srt ? "," : "."
        let blocks = rows.enumerated().map { index, row in
            let interval = "\(Self.timestamp(row.start, separator: separator)) --> \(Self.timestamp(row.end, separator: separator))"
            // Blank lines are cue delimiters. Escape text that players could
            // otherwise interpret as cue markup.
            let text = row.sentence.split(whereSeparator: \.isNewline).joined(separator: "\n")
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return "\(index + 1)\n\(interval)\n\(text)"
        }
        let prefix = format == .vtt ? "WEBVTT\n\n" : ""
        return Data((prefix + blocks.joined(separator: "\n\n") + "\n").utf8)
    }

    private func pdf() throws -> Data {
        let output = NSMutableData()
        var paper = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let sink = CGDataConsumer(data: output),
              let context = CGContext(consumer: sink, mediaBox: &paper, [kCGPDFContextTitle: title] as CFDictionary) else {
            throw AppError.message("Не удалось создать PDF.")
        }
        let heading = CTFontCreateWithName("Helvetica-Bold" as CFString, 18, nil)
        let body = CTFontCreateWithName("Helvetica" as CFString, 11, nil)
        let document = NSMutableAttributedString(string: title + "\n\n", attributes: [.font: heading])
        document.append(NSAttributedString(string: plainText, attributes: [.font: body]))
        let layout = CTFramesetterCreateWithAttributedString(document)
        let path = CGPath(rect: paper.insetBy(dx: 48, dy: 48), transform: nil)

        // Lay out as many UTF-16 characters as fit on each page. Core Text
        // handles multiline cues, Cyrillic and font fallback across page breaks.
        var position = 0
        while position < document.length {
            let frame = CTFramesetterCreateFrame(layout, CFRange(location: position, length: 0), path, nil)
            let printed = CTFrameGetVisibleStringRange(frame).length
            guard printed > 0 else { throw AppError.message("Не удалось разместить текст на странице PDF.") }
            context.beginPDFPage(nil)
            CTFrameDraw(frame, context)
            context.endPDFPage()
            position += printed
        }
        context.closePDF()
        return output as Data
    }
}
