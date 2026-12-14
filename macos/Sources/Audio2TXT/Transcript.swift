import Foundation

struct Transcript: Codable, Equatable, Sendable {
    struct Cue: Codable, Equatable, Sendable {
        let start: Int
        let end: Int
        let speaker: String?
        let text: String
    }
    let speakers: [String: String]
    let cues: [Cue]

    // Версия хранится у ссылки на кабинет, а не в JSON расшифровки.
    // Для ранее загруженных документов берём её при выборе текста.
    private var editedInCabinet = false
    private enum CodingKeys: String, CodingKey { case speakers, cues }

    init(speakers: [String: String], cues: [Cue]) {
        self.speakers = speakers
        self.cues = cues
    }

    func withCabinetVersion(_ version: Int?) -> Self {
        var copy = self
        copy.editedInCabinet = (version ?? 0) > 0
        return copy
    }
}

// Оба приложения Apple читают один документ. Для чтения и экспорта объединяем
// части одной фразы, оставляя исходные интервалы в хранилище и синхронизации.
extension Transcript {
    struct ReadingParagraph {
        let cues: ArraySlice<Cue>
        let text: String
        // Каждый абзац создаётся из непустого среза, а начало первого
        // фрагмента — общая точка перехода в плеере и экспорте.
        var start: Int { cues[cues.startIndex].start }
        var speaker: String? { cues.first?.speaker }
    }

    var joinedCues: [Cue] {
        if editedInCabinet { return cues }
        return readingParagraphs.map { paragraph in
            let parts = paragraph.cues
            let first = parts[parts.startIndex]
            // В отдельной реплике сохраняем исходное форматирование, включая
            // отступы. При наложении раньше начавшаяся часть может кончиться
            // позже последней, поэтому берём самую позднюю границу всего среза.
            if parts.count == 1 { return first }
            let end = parts.reduce(first.end) { max($0, $1.end) }
            return Cue(start: paragraph.start, end: end, speaker: paragraph.speaker, text: paragraph.text)
        }
    }

    var readingParagraphs: [ReadingParagraph] {
        // После ручной правки нет надёжного способа отличить намеренное
        // деление от границы распознавания. Уважаем разбивку всего документа.
        if editedInCabinet {
            return cues.indices.map { ReadingParagraph(cues: cues[$0...$0], text: cues[$0].text) }
        }
        var result: [ReadingParagraph] = []
        var first = cues.startIndex
        for index in cues.indices {
            let current = cues[index]
            let text = current.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextIndex = index + 1
            if nextIndex < cues.endIndex, let speaker = current.speaker,
               !speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               speaker == cues[nextIndex].speaker,
               cues[nextIndex].start - current.end <= 3_000 {
                // Проверяем только стык. Внутри фрагмента нет таймкода
                // каждого предложения. Кавычка после точки её не отменяет.
                let last = text.last { !"»”’\"')]".contains($0) }
                if last.map({ !".!?…".contains($0) }) ?? true { continue }
            }
            // Срез удерживает исходные метки. Соединяем строки ровно один
            // раз на абзац, даже если монолог длинный и без пунктуации.
            let parts = cues[first...index]
            result.append(ReadingParagraph(cues: parts, text: parts.map {
                $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }.joined(separator: " ")))
            first = nextIndex
        }
        return result
    }
}
