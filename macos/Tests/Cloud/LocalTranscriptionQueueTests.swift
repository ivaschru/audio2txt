import Foundation
import XCTest
@testable import Audio2TXT

@MainActor
final class LocalTranscriptionQueueTests: XCTestCase {
    // Управляем моментом выхода из движка. Даже после отмены он может
    // досчитать уже начатый блок или прислать готовый результат.
    @MainActor private final class Engine {
        var started: [UUID] = []
        var progress: ((String, Int) -> Void)?
        var pending: CheckedContinuation<Data, Error>?

        func run(_ job: LocalTranscription, file: URL, models: URL, duration: TimeInterval,
                 progress: @escaping (String, Int) -> Void) async throws -> Data {
            XCTAssertNil(pending, "Две записи одновременно заняли движок")
            started.append(job.itemID)
            self.progress = progress
            progress("Распознаём речь", 15)
            return try await withCheckedThrowingContinuation { pending = $0 }
        }

        func finish(_ result: Result<Data, Error>) {
            let current = pending
            pending = nil
            current?.resume(with: result)
        }
    }

    private func library(_ root: URL, _ items: [Item], engine: Engine) throws -> Library {
        let models = root.appendingPathComponent("Models-v1")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data().write(to: models.appendingPathComponent(Offline.modelMarker))
        for item in items {
            let folder = root.appendingPathComponent(item.id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(item.title.utf8).write(to: folder.appendingPathComponent("mix.m4a"))
        }
        try JSONEncoder().encode(items).write(to: root.appendingPathComponent("library.json"))
        return Library(libraryRoot: root, restoreAccount: false, recognizeLocal: engine.run)
    }

    // Дожидаемся перехода очереди на MainActor без привязки к скорости CI.
    private func waitUntil(_ ready: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            if ContinuousClock.now >= deadline {
                XCTFail("Очередь не перешла в ожидаемое состояние", line: line)
                throw CancellationError()
            }
            await Task.yield()
        }
    }

    private let result = Data(#"{"duration_ms":2000,"speakers":{},"cues":[{"start":0,"end":900,"text":"Готово"}]}"#.utf8)

    func testCancelKeepsAudioAndEditsAndWaitsForEngine() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = Transcript(speakers: [:], cues: [.init(start: 0, end: 900, speaker: nil, text: "Ручной текст")])
        let first = Item(title: "Первая", duration: 2, audioFile: "mix.m4a", localText: old, localEdited: true)
        let second = Item(title: "Вторая", duration: 2, audioFile: "mix.m4a")
        let third = Item(title: "Третья", duration: 2, audioFile: "mix.m4a")
        let engine = Engine()
        let model = try library(root, [first, second, third], engine: engine)
        for item in [first, second, second, third] { await model.transcribe(item) }
        try await waitUntil { engine.pending != nil }
        XCTAssertEqual(engine.started, [first.id])
        XCTAssertTrue(model.recognizing(first))
        XCTAssertEqual(model.transcriptionProgress(for: first), "15% · Распознаём речь")
        XCTAssertEqual(model.localState(for: first)?.actionTitle, "Отменить")
        XCTAssertFalse(model.recognizing(second))
        XCTAssertEqual(model.localState(for: second)?.actionTitle, "Убрать из очереди")
        XCTAssertEqual(model.localState(for: third), .waiting(3))
        XCTAssertFalse(model.canRemoveFromMac(third))
        XCTAssertFalse(model.canRestartForUpdate)
        XCTAssertTrue(model.canStartCloud)

        model.cancelLocalTranscription(second.id)
        XCTAssertTrue(model.canRemoveFromMac(second))
        XCTAssertEqual(model.transcriptionProgress(for: third), "В очереди · №2")
        model.cancelLocalTranscription(first.id)
        let late = try XCTUnwrap(engine.progress)
        late("Завершение", 100)
        XCTAssertEqual(model.localState(for: first), .stopping)
        XCTAssertNil(model.localState(for: first)?.actionTitle)
        XCTAssertEqual(model.localState(for: third), .waiting(2))
        engine.finish(.success(result))
        try await waitUntil { engine.started.count == 2 }
        XCTAssertEqual(engine.started, [first.id, third.id])
        late("Завершение", 100)
        XCTAssertEqual(model.localState(for: third), .running("15% · Распознаём речь"))
        engine.finish(.success(result))
        try await waitUntil { !model.isBusy(third) }
        XCTAssertTrue(model.canRestartForUpdate)
        XCTAssertNil(model.failure)

        // Читаем с диска после сохранения следующей записи. Поздний результат
        // отменённой не должен стать даже предложением сравнить две версии.
        let saved = Library(libraryRoot: root, restoreAccount: false)
        let original = try XCTUnwrap(saved.items.first { $0.id == first.id })
        XCTAssertEqual(original.localText, old)
        XCTAssertEqual(original.localEdited, true)
        XCTAssertNil(original.histories)
        XCTAssertNil(original.transcriptionSavedAt)
        let file = root.appendingPathComponent(first.id.uuidString).appendingPathComponent("mix.m4a")
        XCTAssertEqual(try Data(contentsOf: file), Data(first.title.utf8))
        XCTAssertEqual(saved.items.first { $0.id == third.id }?.localText?.cues.first?.text, "Готово")
    }

    func testAdvanceAfterSuccessAndSkipRemovedWaitingItem() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let items = ["Первая", "Вторая", "Третья"].map { Item(title: $0, duration: 2, audioFile: "mix.m4a") }
        let engine = Engine()
        let model = try library(root, items, engine: engine)
        for item in items { await model.transcribe(item) }
        try await waitUntil { engine.pending != nil }
        model.cancelLocalTranscription(items[1].id)
        engine.finish(.success(result))
        try await waitUntil { engine.started.count == 2 }
        XCTAssertEqual(engine.started, [items[0].id, items[2].id])
        XCTAssertFalse(model.canRestartForUpdate)
        engine.finish(.success(result))
        try await waitUntil { model.canRestartForUpdate }
        XCTAssertNil(model.failure)
        XCTAssertEqual(Set(model.items.filter { $0.localText != nil }.map(\.id)), Set(engine.started))
    }

    func testRetryAfterCancellationAndAdvanceAfterError() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = Item(title: "Первая", duration: 2, audioFile: "mix.m4a")
        let second = Item(title: "Вторая", duration: 2, audioFile: "mix.m4a")
        let engine = Engine()
        let model = try library(root, [first, second], engine: engine)
        await model.transcribe(first)
        try await waitUntil { engine.pending != nil }
        let late = try XCTUnwrap(engine.progress)
        model.cancelLocalTranscription(first.id)
        engine.finish(.failure(CancellationError()))
        try await waitUntil { !model.isBusy(first) }
        XCTAssertNil(model.failure)

        await model.transcribe(first)
        await model.transcribe(second)
        try await waitUntil { engine.pending != nil }
        late("Завершение", 100)
        XCTAssertEqual(model.localState(for: first), .running("15% · Распознаём речь"))
        engine.finish(.failure(AppError.message("Сбой распознавания")))
        try await waitUntil { engine.started.count == 3 }
        XCTAssertEqual(engine.started, [first.id, first.id, second.id])
        XCTAssertTrue(model.failure?.contains(first.title) == true)
        engine.finish(.success(result))
        try await waitUntil { !model.isBusy(second) }
        // Запись индекса сортирует библиотеку по дате, независимо от порядка запуска.
        XCTAssertNil(try XCTUnwrap(model.items.first { $0.id == first.id }).localText)
        XCTAssertNotNil(try XCTUnwrap(model.items.first { $0.id == second.id }).localText)
    }
}
