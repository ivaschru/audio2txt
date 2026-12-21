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
    private static let prepositions: Set<String> = [
        "в", "во", "к", "ко", "с", "со", "у", "о", "об", "из", "на", "по",
        "за", "от", "до", "для", "под", "при", "без", "про", "над", "через"
    ]

    // Для объединения нужны исходные ID по обе стороны пропуска. Номер
    // другого участника в остальной записи этому не мешает. Строка с
    // ответом может принадлежать собеседнику даже посреди монолога.
    private static let answers: Set<String> = [
        "да", "нет", "ага", "угу", "неа", "ок", "окей", "ладно", "хорошо", "понятно", "конечно", "спасибо"
    ]
    private static let answerEdges = CharacterSet(charactersIn: " ,:;–—-«»“”\"'().!?…")

    private static func endsSentence(_ text: String) -> Bool {
        // Закрывающая кавычка или скобка не отменяет конец предложения.
        let last = text.last { !"»”’\"')]".contains($0) }
        return last.map { ".!?…".contains($0) } ?? false
    }

    private static func startsNextSentence(_ left: Cue, _ part: Cue, _ right: Cue) -> Bool {
        guard let speaker = left.speaker, !speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              speaker == right.speaker, part.start < part.end, part.end - part.start <= 250,
              part.end <= right.start, right.start - part.end <= 200, right.start - left.end <= 3000,
              endsSentence(left.text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        let word = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return word.first?.isUppercase == true && word.allSatisfy(\.isLetter) && !answers.contains(word.lowercased())
            && right.text.trimmingCharacters(in: .whitespacesAndNewlines).first?.isLowercase == true
    }

    // После точки метка относится к началу правой реплики. В проекции
    // меняется только метка слова. Время, исходный документ и опоры
    // для соседних пропусков берём из неизменённого массива.
    private func withLeadingWords() -> [Cue] {
        var displayCues = cues
        var latestEnd = 0
        for index in cues.indices {
            let part = cues[index]
            if index > 0, index + 1 < cues.endIndex, latestEnd <= part.start,
               part.speaker?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
               Self.startsNextSentence(cues[index - 1], part, cues[index + 1]) {
                displayCues[index] = Cue(start: part.start, end: part.end, speaker: cues[index + 1].speaker, text: part.text)
            }
            latestEnd = max(latestEnd, part.end)
        }
        return displayCues
    }

    private static func continuesPhrase(_ left: Cue, _ part: Cue, _ right: Cue, monologue: Bool) -> Bool {
        guard right.speaker == left.speaker, part.start < part.end, part.end <= right.start,
              right.start - left.end <= 3000 else { return false }
        let original = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = original.lowercased()
        if monologue && prepositions.contains(text) { return true }

        // Проверяем короткое продолжение у края реплики. В контрольной
        // встрече почти все такие слова укладываются в секунду с зазором
        // до 400 мс хотя бы с одной стороны. Не соединяем две отдельные фразы.
        let before = part.start - left.end
        let after = right.start - part.end
        guard part.end - part.start <= 1000 else { return false }
        // У числа «18 000» паузы вокруг группы разрядов могут быть
        // длиннее, чем внутри слова. Сохраняем общий предел в три секунды.
        if text.count == 3, text.allSatisfy(\.isWholeNumber),
           left.text.trimmingCharacters(in: .whitespacesAndNewlines).last?.isWholeNumber == true { return true }
        guard min(before, after) <= 400 else { return false }
        // Несколько слов после паузы или с заглавной буквы могут
        // составлять самостоятельный ответ, например «Давай тогда.».
        if original.contains(where: \.isWhitespace),
           original.first?.isUppercase == true || max(before, after) > 400 { return false }
        if answers.contains(text.trimmingCharacters(in: answerEdges)) {
            // Вставное «…, да, …» на одном кадре GigaAM продолжаем только
            // рядом с запятой. Отдельное «Да» не получает чужую метку.
            return original == "да," && left.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(",")
                && part.end - part.start == 40 && before <= 400
        }
        // Точку разрешаем только в конце слова у левого края, когда
        // справа начинается новое предложение. После неё сохраняем разрыв.
        if text.hasSuffix(".") && before <= 400 &&
            right.text.trimmingCharacters(in: .whitespacesAndNewlines).first?.isUppercase == true {
            return !text.dropLast().contains(where: { ".!?…".contains($0) })
        }
        return !text.contains(where: { ".!?…".contains($0) })
    }

    struct ReadingParagraph {
        let cues: ArraySlice<Cue>
        let text: String
        // Каждая реплика создаётся из непустого среза, а начало первого
        // фрагмента — общая точка перехода в плеере и экспорте.
        var start: Int { cues[cues.startIndex].start }
        var speaker: String? { cues.first?.speaker }
    }

    var joinedCues: [Cue] {
        joinedCues(legacyGrouping: false)
    }

    // Только для распознавания автоматически созданных черновиков старого Mac.
    // Общая сборка текста и времён не расходится между чтением и восстановлением.
    func joinedCues(legacyGrouping: Bool, repairLeadingWords: Bool = true) -> [Cue] {
        if editedInCabinet { return cues }
        return paragraphs(legacyGrouping: legacyGrouping, repairLeadingWords: repairLeadingWords).map { paragraph in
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

    var readingParagraphs: [ReadingParagraph] { paragraphs(legacyGrouping: false) }

    // До 1.6.3 соединяли только предлог в монологе и учитывали конец
    // непосредственного соседа, даже если раньше была более длинная реплика.
    private func joinsLegacyPreposition(_ index: Int, monologue: Bool) -> Bool {
        let left = cues[index], gap = cues[index + 1], right = cues[index + 2]
        return monologue && left.end <= gap.start && gap.end <= right.start &&
            right.speaker == left.speaker && right.start - left.end <= 3000 &&
            Self.prepositions.contains(gap.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private func paragraphs(legacyGrouping: Bool, repairLeadingWords: Bool = true) -> [ReadingParagraph] {
        // После ручной правки нет надёжного способа отличить намеренное
        // деление от границы распознавания. Уважаем разбивку всего документа.
        if editedInCabinet {
            return self.cues.indices.map { index in
                ReadingParagraph(cues: self.cues[index...index], text: self.cues[index].text)
            }
        }
        let cues = !legacyGrouping && repairLeadingWords ? withLeadingWords() : self.cues
        // Смотрим на метки реальных реплик, включая старые расшифровки.
        // В справочнике могут оставаться неиспользуемые имена. Обходим
        // документ дополнительно только при подходящем разрыве фразы.
        lazy var singleSpeaker = Set(cues.lazy.compactMap(\.speaker).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }).count == 1
        var result: [ReadingParagraph] = []
        var first = cues.startIndex
        var joinedPart: Int?
        var latestEnd = 0
        for index in cues.indices {
            let current = cues[index]
            // Длинная реплика другого человека может продолжаться за
            // вложенной короткой. Проверяем и её, без обхода всей истории.
            latestEnd = max(latestEnd, current.end)
            if index == joinedPart { continue }
            let text = current.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextIndex = index + 1
            if nextIndex < cues.endIndex, let speaker = current.speaker,
               !speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !Self.endsSentence(text) {
                let next = cues[nextIndex]
                if speaker == next.speaker, next.start - current.end <= 3_000 { continue }
                if nextIndex + 1 < cues.endIndex,
                   next.speaker?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                   legacyGrouping ? joinsLegacyPreposition(index, monologue: singleSpeaker) :
                    (latestEnd <= next.start && Self.continuesPhrase(current, next, cues[nextIndex + 1], monologue: singleSpeaker)) {
                    // Пустая метка остаётся в исходном срезе. Если слово
                    // завершает фразу, на следующем шаге закрываем срез.
                    if !next.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(".") {
                        joinedPart = nextIndex
                    }
                    continue
                }
            }
            // Срез удерживает метки представления. Соединяем строки ровно один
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
