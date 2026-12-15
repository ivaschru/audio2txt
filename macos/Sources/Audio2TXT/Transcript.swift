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

extension Array where Element == Transcript.Cue {
    // Время плеера задано в секундах. Переводим в них границы, чтобы при
    // нажатии на таймкод сравнивать те же значения без округления позиции.
    // В местах наложения берём последнюю подходящую реплику документа.
    func playingIndex(at seconds: Double?) -> Int? {
        guard let seconds else { return nil }
        return lastIndex { Double($0.start) / 1000 <= seconds && seconds < Double($0.end) / 1000 }
    }
}

// Оба приложения Apple читают один документ. Для чтения и экспорта объединяем
// части одной фразы, оставляя исходные интервалы в хранилище и синхронизации.
extension Transcript {
    // Короткое служебное слово может попасть в зазор между двумя
    // интервалами диаризации. Не распространяем правило на произвольные
    // ответы без говорящего, например «да» или «нет».
    private static let prepositions: Set<String> = [
        "в", "во", "к", "ко", "с", "со", "у", "о", "об", "из", "на", "по",
        "за", "от", "до", "для", "под", "при", "без", "про", "над", "через"
    ]

    struct ReadingParagraph {
        let cues: ArraySlice<Cue>
        let text: String
        // Каждая реплика создаётся из непустого среза, а начало первого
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
        // Смотрим на метки реальных реплик, включая старые расшифровки.
        // В справочнике могут оставаться неиспользуемые имена. Обходим
        // документ дополнительно только при подходящем разрыве фразы.
        lazy var singleSpeaker = Set(cues.lazy.compactMap(\.speaker).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }).count == 1
        var result: [ReadingParagraph] = []
        var first = cues.startIndex
        var joinedPreposition: Int?
        for index in cues.indices {
            // С обеих сторон предлога уже проверены границы. Сам фрагмент
            // остаётся в исходном срезе вместе со временем и пустой меткой.
            if index == joinedPreposition { continue }
            let current = cues[index]
            let text = current.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextIndex = index + 1
            // Кавычка после точки не отменяет границу предложения.
            let last = text.last { !"»”’\"')]".contains($0) }
            if nextIndex < cues.endIndex, let speaker = current.speaker,
               !speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               last.map({ !".!?…".contains($0) }) ?? true {
                let next = cues[nextIndex]
                if speaker == next.speaker, next.start - current.end <= 3_000 { continue }
                // Три секунды считаем на весь зазор, включая предлог.
                // При наложении или в диалоге нельзя приписать его соседу.
                if nextIndex + 1 < cues.endIndex,
                   next.speaker?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                   Self.prepositions.contains(next.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
                   current.end <= next.start {
                    let right = cues[nextIndex + 1]
                    if right.speaker == speaker, next.end <= right.start,
                       right.start - current.end <= 3_000, singleSpeaker {
                        joinedPreposition = nextIndex
                        continue
                    }
                }
            }
            // Срез удерживает исходные метки. Соединяем строки ровно один
            // раз на реплику, даже если монолог длинный и без пунктуации.
            let parts = cues[first...index]
            result.append(ReadingParagraph(cues: parts, text: parts.map {
                $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }.joined(separator: " ")))
            first = nextIndex
        }
        return result
    }
}
