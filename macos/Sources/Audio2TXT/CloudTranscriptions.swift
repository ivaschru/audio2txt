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
    // В списке показываем короткую причину, в карточке — подробности.
    // Тайм-аут передачи случается ещё до создания задания распознавания.
    enum Issue {
        case failure(title: String, detail: String)
        case insufficientFunds(priceKopecks: Int?)

        init(_ detail: String, title: String = "Ошибка расшифровки в облаке") {
            self = .failure(title: title, detail: detail)
        }

        var title: String {
            switch self {
            case .failure(let title, _): title
            case .insufficientFunds: "Не хватает минут"
            }
        }

        var needsFunds: Bool {
            if case .insufficientFunds = self { return true }
            return false
        }
    }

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
