import Foundation

// Один контракт для обеих программ. Дата создания может измениться без
// новой версии текста. Поле localId связывает отправку с исходной записью.
struct CloudEntry: Codable {
    let id: String
    let title: String
    let duration: Int
    let created: Double
    let recordedAt: Double?
    let needsRecordedAt: Bool?
    let version: Int
    let audio: Bool
    let localId: UUID?
    // Older servers only exposed a document revision. New servers increment
    // version for every edit, including renames and moves to the shared trash.
    var documentVersion: Int? = nil
    var trashedAt: Double? = nil
    // Omitted by older servers, whose library has only finished transcripts.
    var hasTranscript: Bool? = nil
    var recordingSource: String? = nil
    var transcriptionJobId: String? = nil
}

struct LibraryPage: Decodable {
    let entries: [CloudEntry]
    let removedIds: [String]?
    let nextCursor: String?
    let hasMore: Bool?
    let reset: Bool?
    var supportsRecordingCards: Bool? = nil
}

struct LibraryChanges {
    private(set) var entries = [String: CloudEntry]()
    private var removed = Set<String>()
    private var fullSnapshot = false
    private(set) var nextCursor: String?
    private(set) var supportsRecordingCards = false

    // Сравниваем только ссылки, известные до запроса. В частности, запись,
    // загруженная параллельно с полной сверкой, ещё не попала в её снимок.
    func removals(from linked: Set<String>) -> Set<String> {
        fullSnapshot ? linked.subtracting(entries.keys) : linked.intersection(removed)
    }

    // До последней страницы держим только метаданные. Если запись несколько
    // раз поменялась, загружаем один документ по её последнему состоянию.
    static func read(cursor: String?, includeRecordings: Bool = false,
                     fetch: (String) async throws -> LibraryPage) async throws -> Self {
        var changes = Self()
        let query = includeRecordings ? "?sync=1&cards=1" : "?sync=1"
        var path = query + (cursor.map { "&cursor=\($0)" } ?? "")
        var legacy = false
        var first = true
        while true {
            try Task.checkCancellation()
            let page = try await fetch("/api/v1/macos/library" + path)
            try Task.checkCancellation()
            changes.supportsRecordingCards = page.supportsRecordingCards == true
            for entry in page.entries {
                changes.entries[entry.id] = entry
                changes.removed.remove(entry.id)
            }

            // Старый API игнорирует sync и уже вернул первую полную страницу.
            // Нельзя смешивать протоколы в середине ответа: неполный снимок
            // привёл бы к отвязке доступных в кабинете записей.
            if first && page.nextCursor == nil && page.removedIds == nil && page.hasMore == nil && page.reset == nil {
                legacy = true
                changes.fullSnapshot = true
            }
            if legacy {
                guard let last = page.entries.last else { return changes }
                let next = "?after=\(last.id)"
                guard next != path else { throw URLError(.badServerResponse) }
                path = next
            } else {
                guard let next = page.nextCursor, let more = page.hasMore,
                      let reset = page.reset, let removed = page.removedIds,
                      first || !reset else { throw URLError(.badServerResponse) }
                if reset { changes.fullSnapshot = true }
                for id in removed {
                    changes.entries.removeValue(forKey: id)
                    changes.removed.insert(id)
                }
                changes.nextCursor = next
                // Страница может содержать только удаления или ни одной
                // видимой записи. Продолжение определяет исключительно hasMore.
                if !more { return changes }
                let following = query + "&cursor=\(next)"
                guard following != path else { throw URLError(.badServerResponse) }
                path = following
            }
            first = false
        }
    }
}

// Курсор принадлежит паре библиотека/аккаунт. Отдельный маленький индекс
// позволяет сохранить новую позицию без перезаписи всех текстов. При потере
// индекса безопасно повторить сверку. Обратный порядок записи опасен, поэтому
// вызываем commit только после сохранения всех изменений в library.json.
struct LibraryCursors {
    private var positions = [String: String]()
    private let filename: String

    init(filename: String = "library-sync.json") { self.filename = filename }

    mutating func load(in root: URL) {
        let url = root.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("library.json").path),
              let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([String: String].self, from: data) else {
            positions = [:]
            return
        }
        positions = saved
    }

    subscript(owner: String) -> String? { positions[owner] }

    mutating func commit(_ cursor: String?, for owner: String, in root: URL) throws {
        guard positions[owner] != cursor else { return }
        var updated = positions
        updated[owner] = cursor
        try JSONEncoder().encode(updated).write(to: root.appendingPathComponent(filename), options: .atomic)
        positions = updated
    }
}
