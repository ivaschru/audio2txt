import Foundation

/// Один отправитель на каждый файл. Атомарная замена не позволяет второму
/// процессу увидеть частично записанный JSON. В группу не попадают звук,
/// словарь, содержимое поля ввода и данные аккаунта.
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
