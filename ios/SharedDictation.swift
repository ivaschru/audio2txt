import Foundation
import Audio2TXTEditor

/// Диктовка из «+» и оба пути клавиатуры читают одну настройку устройства.
/// Если клавиатуре закрыт общий контейнер, её обычный запрос доступа
/// остаётся прежним. В настройку не попадают ни текст, ни аудио.
enum PhraseEditor {
    static let preferences = UserDefaults(suiteName: "group.ru.audio2txt.ios")
    static var enabled: Bool { preferences?.object(forKey: "smartFormatting") as? Bool ?? true }
    private static let queue = DispatchQueue(label: "ru.audio2txt.phrase", qos: .userInitiated)

    // Приложение загружает граф один раз в App Group. Расширение только
    // читает проверенный файл, не скачивает и не копирует его при открытии.
    static let digest = "39ed4bff380acdfd969e484544067296016cfd79fa3c749072bc75ef59039e2f"
    static var modelURL: URL {
        let root = DictationChannel.shared?.folder.deletingLastPathComponent() ?? URL.applicationSupportDirectory
        return root.appending(path: "DictationModels/editor-v11.ort")
    }

    static func apply(_ raw: String, enabled: Bool) async -> String {
        guard enabled, !raw.isEmpty else { return raw }
        return await withCheckedContinuation { continuation in
            queue.async {
                let file = modelURL
                guard (try? String(contentsOf: file.appendingPathExtension("sha256"), encoding: .utf8)) == digest,
                      FileManager.default.fileExists(atPath: file.path) else {
                    continuation.resume(returning: raw)
                    return
                }
                let output = FormatVoice(raw, file.path) ?? raw
                // В обоих процессах освобождаем отображение весов сразу
                // после готовой фразы, без фонового таймера.
                ReleaseFormatter()
                continuation.resume(returning: output)
            }
        }
    }
}


/// Один отправитель на каждый файл. Атомарная замена не позволяет второму
/// процессу увидеть частично записанный JSON. В группу не попадают звук,
/// содержимое поля ввода и данные аккаунта. Снимок словаря и проверенные
/// веса лежат отдельно от временного обмена с приложением.
struct DictationChannel {
    enum Action: String, Codable { case record, finish, cancel, close }
    enum Phase: String, Codable { case ready, listening, decoding, result, failed }

    struct Command: Codable {
        let session: UUID
        let phrase: UUID
        let action: Action
        var updated = Date()
    }

    struct State: Codable {
        let session: UUID
        var phrase: UUID?
        var phase: Phase = .ready
        var updated = Date()

        // После закрытия клавиатуры или смены поля предыдущая фраза уже
        // никому не принадлежит. Больше её нельзя начинать или вставлять.
        func accepts(_ command: Command, now: Date = Date()) -> Bool {
            guard command.session == session, abs(now.timeIntervalSince(command.updated)) < 4 else { return false }
            switch command.action {
            case .record: return phase == .ready || command.phrase == phrase
            case .finish, .cancel: return command.phrase == phrase
            case .close: return true
            }
        }
    }

    struct Reply: Codable {
        let session: UUID
        let phrase: UUID
        let message: String
    }

    let folder: URL

    static var shared: Self? {
        guard let root = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.ru.audio2txt.ios") else { return nil }
        return Self(folder: root.appending(path: "Keyboard", directoryHint: .isDirectory))
    }

    private func read<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: folder.appending(path: name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, _ name: String) throws {
        try JSONEncoder().encode(value).write(to: folder.appending(path: name), options: .atomic)
    }

    var state: State? {
        guard let state: State = read("state"), abs(state.updated.timeIntervalSinceNow) < 4 else { return nil }
        return state
    }

    var command: Command? { read("request") }
    func send(_ command: Command) throws { try write(command, "request") }
    func publish(_ state: State) throws { try write(state, "state") }
    func deliver(_ reply: Reply) throws { try write(reply, "reply") }

    // Получатель забирает текст один раз. Если поле изменилось, клавиатура
    // отзывает запрос, а основной процесс удаляет невостребованный ответ.
    func take(session: UUID, phrase: UUID) -> String? {
        guard let reply: Reply = read("reply"), reply.session == session, reply.phrase == phrase else { return nil }
        discardReply()
        return reply.message
    }

    func discardReply() { try? FileManager.default.removeItem(at: folder.appending(path: "reply")) }
    func reset() { try? FileManager.default.removeItem(at: folder) }
}

extension DictationChannel {
    // Both targets read the same immutable version. Keep the native app's
    // existing model paths, including for installs upgraded in place.
    private var root: URL { folder.deletingLastPathComponent() }
    var weights: URL { root.appending(path: "KeyboardGigaAM-f19f6cc", directoryHint: .isDirectory) }
    private var settings: URL { root.appending(path: "KeyboardDictionary.json") }

    func share(_ dictionary: TranscriptionDictionary) throws {
        // Remove the previous account's snapshot if a replacement cannot
        // be written. A missing snapshot prevents dictation with stale spelling rules.
        do {
            try JSONEncoder().encode(dictionary).write(to: settings, options: [.atomic, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: settings)
            throw error
        }
    }

    var dictionary: TranscriptionDictionary? {
        guard let data = try? Data(contentsOf: settings) else { return nil }
        return try? JSONDecoder().decode(TranscriptionDictionary.self, from: data)
    }

    func makeServer(app: URL) throws -> EngineLocalServer {
        let weights = weights
        return try EngineLocalServer(resources: app.appending(path: "PortableEngine"),
                                     panel: app.appending(path: "Panel")) { path in
            let file = String(path.split(separator: "/").last ?? "")
            guard ["encoder.int8.onnx", "decoder.onnx", "joiner.onnx", "tokens.txt"].contains(file),
                  path == "model/f19f6cc/" + file else { return nil }
            return weights.appending(path: file)
        }
    }
}
