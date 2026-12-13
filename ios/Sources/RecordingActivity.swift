import ActivityKit
import AppIntents
import Foundation

struct RecordingActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let startedAt: Date
        let pausedSeconds: Int?
    }

    let recordingID: UUID

    var recordingURL: URL {
        URL(string: "ru.audio2txt.ios://recording/\(recordingID.uuidString)")!
    }
}

@MainActor
enum RecordingActivityActions {
    // WidgetKit runs LiveActivityIntent in the app process. The app binds
    // these actions to its existing recorder so no second audio session is opened.
    static var setPaused: ((UUID, Bool) -> Void)?
    static var stop: ((UUID) -> Void)?
}

struct SetRecordingPaused: LiveActivityIntent {
    static let title: LocalizedStringResource = "Пауза записи Audio2TXT"
    @Parameter(title: "Запись") var id: String
    @Parameter(title: "Пауза") var pause: Bool

    init() {}
    init(id: UUID, pause: Bool) {
        self.id = id.uuidString
        self.pause = pause
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: id) { RecordingActivityActions.setPaused?(id, pause) }
        return .result()
    }
}

struct StopRecordingActivity: LiveActivityIntent {
    static let title: LocalizedStringResource = "Остановить запись Audio2TXT"
    @Parameter(title: "Запись") var id: String

    init() {}
    init(id: UUID) { self.id = id.uuidString }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: id) { RecordingActivityActions.stop?(id) }
        return .result()
    }
}
