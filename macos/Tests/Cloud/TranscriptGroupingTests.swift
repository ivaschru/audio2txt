import Foundation
import XCTest
@testable import Audio2TXT

final class TranscriptGroupingTests: XCTestCase {
    private let owner = "test-owner"
    // 1.6.2 оставляла слово с пустой меткой отдельной репликой в диалоге.
    // Начиная с 1.6.3 оно входит в ту же фразу, что оба соседа.
    private let raw = Transcript(speakers: ["a": "Ира", "b": "Иван"], cues: [
        .init(start: 0, end: 500, speaker: "a", text: "Слово как"),
        .init(start: 520, end: 690, speaker: nil, text: "бы"),
        .init(start: 700, end: 1200, speaker: "a", text: "пропало."),
        .init(start: 1300, end: 2000, speaker: "b", text: "Вижу.")
    ])

    private func oldConflict() -> Item {
        var item = Item(title: "Тест", duration: 2, localText: raw)
        item.links[owner] = .init(id: "server", version: 1, audio: false, documentVersion: 0, hasTranscript: true)
        item.cabinetTexts[owner] = raw.editable.withCabinetVersion(0)
        // При расхождении старый клиент сам ставил manual. Настоящий ввод
        // через writeText дополнительно сохраняет исходник для отмены.
        item.enqueue(owner) {
            $0.document = raw
            $0.baseDocumentVersion = 0
            $0.manual = true
            $0.title = "Новое имя"
        }
        item.putHistory(TranscriptHistory(conflict: true), owner)
        return item
    }

    @MainActor
    private func reopen(_ item: Item) throws -> Item {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try JSONEncoder().encode([item]).write(to: root.appendingPathComponent("library.json"))
        return try XCTUnwrap(Library(libraryRoot: root, restoreAccount: false).activeItem)
    }

    @MainActor
    func testMachineConflictAfterUpgrade() async throws {
        let item = try reopen(oldConflict())
        XCTAssertNotEqual(item.history(owner).conflict, true)
        XCTAssertEqual(item.workingText(owner)?.joinedCues, raw.joinedCues)
        XCTAssertEqual(item.workingText(owner)?.joinedCues.count, 2)
        XCTAssertEqual(item.localText?.cues, raw.cues)
        XCTAssertNil(item.pendingEdits?[owner]?.document)
        XCTAssertEqual(item.sendableEdit(owner)?.title, "Новое имя")
        XCTAssertNil(item.legacyAlternative(owner))
    }

    @MainActor
    func testManualBoundaryOrContentSurvives() async throws {
        var manual = oldConflict()
        manual.writeText(raw.withCabinetVersion(1), key: owner)
        var versioned = oldConflict()
        versioned.links[owner]?.documentVersion = 1
        var timing = oldConflict()
        timing.enqueue(owner) { $0.document = raw.replacing(0, with: .init(
            start: 0, end: 490, speaker: "a", text: "Слово как")) }
        var rename = oldConflict()
        rename.cabinetTexts[owner] = Transcript(speakers: ["a": "Анна", "b": "Иван"], cues: raw.joinedCues)
        var words = oldConflict()
        words.enqueue(owner) { $0.document = raw.replacing(2, with: .init(
            start: 700, end: 1200, speaker: "a", text: "осталось.")) }
        for other in [manual, versioned, timing, rename, words] {
            let reopened = try reopen(other)
            XCTAssertEqual(reopened.history(owner).conflict, true)
            XCTAssertTrue(reopened.pendingEdits?[owner]?.document?.matches(other.pendingEdits?[owner]?.document) == true)
            XCTAssertNil(reopened.sendableEdit(owner)?.document)
        }
    }
}
