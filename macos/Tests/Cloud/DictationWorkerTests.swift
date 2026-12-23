import Foundation
import XCTest
@testable import Audio2TXT

final class DictationWorkerTests: XCTestCase {
    func testAbortInterruptsDecodeAndDiscardsQueuedWarmup() async throws {
        // Микрофон и модели не нужны. Первый процесс читает PCM и замолкает
        // внутри «декодера». Второй возвращает ответ по тому же протоколу.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bin = root.appendingPathComponent("python/bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        // /usr/bin/python3 у Xcode выбирает программу по имени. exec сохраняет
        // PID дочернего процесса при переходе от обёртки к интерпретатору.
        let command = bin.appendingPathComponent("python")
        try "#!/bin/sh\nexec /usr/bin/python3 \"$@\"\n".write(to: command, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let script = root.appendingPathComponent("worker.py")
        try """
        import json, pathlib, sys, time
        marker = pathlib.Path(sys.argv[1]) / "decoding"
        print('{"ready":true}', flush=True)
        for line in sys.stdin:
            if 'start' in json.loads(line):
                print('{"ready":true}', flush=True)
            elif not marker.exists():
                marker.touch()
                time.sleep(30)
                break
            else:
                print('{"text":"ok"}', flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)

        let worker = DictationWorker(models: root, script: script)
        defer { worker.abort() }
        let chunk = DictationChunk(samples: [0], leadingOverlap: 0, trailingOverlap: 0)
        let first = expectation(description: "Прервано ожидание ответа")
        let stale = expectation(description: "Отменён отложенный прогрев")
        let next = expectation(description: "Новая сессия получила только свой ответ")
        worker.warm(hints: "", spelling: "", smart: false) { result in
            if case .failure(let error) = result { XCTFail(error.localizedDescription) }
        }
        worker.recognize(chunk) { result in
            if case .success = result { XCTFail("Получен ответ отменённой сессии") }
            first.fulfill()
        }
        let deadline = ContinuousClock.now + .seconds(8)
        while !files.fileExists(atPath: root.appendingPathComponent("decoding").path) {
            if ContinuousClock.now >= deadline { return XCTFail("Декодер не получил блок") }
            try await Task.sleep(for: .milliseconds(10))
        }
        worker.warm(hints: "", spelling: "", smart: false) { result in
            guard case .failure(is CancellationError) = result else {
                return XCTFail("При отмене был запущен старый прогрев")
            }
            stale.fulfill()
        }
        worker.abort()
        worker.warm(hints: "", spelling: "", smart: false) { result in
            if case .failure(let error) = result { XCTFail(error.localizedDescription) }
        }
        worker.recognize(chunk) { result in
            XCTAssertEqual(try? result.get(), "ok")
            next.fulfill()
        }
        // Если abort поставит завершение в очередь за чтением, сюда не придёт
        // ни один ответ до выхода тестового процесса через 30 секунд.
        await fulfillment(of: [first, stale, next], timeout: 8, enforceOrder: true)
    }
}
