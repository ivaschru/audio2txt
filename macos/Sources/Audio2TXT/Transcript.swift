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
}

// Оба приложения Apple читают один документ. Абзацы вычисляются только для
// экрана и не участвуют в Codable, синхронизации, редакторе и экспорте.
extension Transcript {
    struct ReadingParagraph {
        let cues: ArraySlice<Cue>
        let text: String
        var speaker: String? { cues.first?.speaker }
    }

    var readingParagraphs: [ReadingParagraph] {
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
