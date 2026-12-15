import Foundation

// Снимок привязан к одному серверному заданию. Сохраняем его вместе с ID,
// чтобы первый клик действовал и после перезапуска во время подготовки цены.
struct CloudStartIntent: Codable, Equatable {
    let job: String
    let dictionary: TranscriptionDictionary
    var cardID: String? = nil
    var preview: Bool? = nil
}

// Фоновые GET не блокируют библиотеку. Только явная отправка файла и POST
// запуска занимают запись, чтобы второй клик не повторил платное действие.
struct CloudTranscriptions {
    enum Phase: Equatable {
        case ready
        case processing(String)
    }

    struct Status: Equatable {
        let job: String
        let phase: Phase
    }

    private var active = Set<UUID>()
    private(set) var statuses = [UUID: Status]()
    var hasActiveRequests: Bool { !active.isEmpty }

    func isActive(_ id: UUID) -> Bool { active.contains(id) }

    mutating func begin(_ id: UUID) -> Bool { active.insert(id).inserted }

    mutating func finish(_ id: UUID) { active.remove(id) }

    mutating func setStatus(_ status: Status?, for id: UUID) { statuses[id] = status }
}
