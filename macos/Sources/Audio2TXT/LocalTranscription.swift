import Foundation

// Фиксируем выбор в момент нажатия «На Mac». Пока запись ждёт, пользователь
// может сменить словарь, режим разделения голосов или аккаунт для других записей.
final class LocalTranscription {
    let itemID: UUID
    let speakers: Bool
    let dictionary: TranscriptionDictionary
    let owner: String?

    init(itemID: UUID, speakers: Bool, dictionary: TranscriptionDictionary, owner: String?) {
        self.itemID = itemID
        self.speakers = speakers
        self.dictionary = dictionary
        self.owner = owner
    }

    enum State: Equatable {
        case running(String)
        case waiting(Int)
        case stopping

        var message: String {
            switch self {
            case .running(let stage): return stage
            case .waiting(let position): return "В очереди · №\(position)"
            case .stopping: return "Отменяем расшифровку…"
            }
        }

        var actionTitle: String? {
            switch self {
            case .running: return "Отменить"
            case .waiting: return "Убрать из очереди"
            case .stopping: return nil
            }
        }
    }

    // В тестах можно задержать ответ движка до отмены, сохранив настоящую
    // логику очереди, декодирования и записи в библиотеку.
    typealias Recognize = @MainActor (LocalTranscription, URL, URL, TimeInterval,
                                      @escaping (String, Int) -> Void) async throws -> Data

    @MainActor
    static func recognize(_ job: LocalTranscription, file: URL, models: URL, duration: TimeInterval,
                          progress: @escaping (String, Int) -> Void) async throws -> Data {
        if let engine = Offline.portableEngine {
            return try await MacTranscriber.transcribe(file, models: models, resources: engine,
                speakers: job.speakers, hotwords: job.dictionary.hotwords, duration: duration, progress: progress)
        }
        // Только сборка разработки без WebKit-ресурсов получает результат
        // через файл. После выхода Python удаляем и незавершённый результат.
        let result = file.deletingLastPathComponent().appendingPathComponent(".transcription-incomplete.json")
        defer { try? FileManager.default.removeItem(at: result) }
        try await Offline.run(interpreter: models.appendingPathComponent("python/bin/python").path,
                              mode: "recognize", models: models,
                              arguments: [file.path, result.path] + (job.speakers ? [] : ["--no-speakers"]),
                              hotwords: job.dictionary.hotwords)
        return try Data(contentsOf: result)
    }
}
