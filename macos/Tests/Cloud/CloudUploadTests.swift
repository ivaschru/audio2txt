import Foundation
import XCTest
@testable import Audio2TXT

// Перехватываем все запросы только тестовой сессии. Даже при неожиданном
// маршруте синтетические данные не могут уйти на настоящий сервер.
private final class UploadProtocol: URLProtocol {
    enum Reply {
        case http(Int, String)
        case lost(URLError.Code)
    }

    @MainActor static var reply: (URLRequest) -> Reply = { _ in .http(400, "{}") }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Task { @MainActor in
            switch Self.reply(request) {
            case let .lost(code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            case let .http(code, body):
                let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(body.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }
}

@MainActor
final class CloudUploadTests: XCTestCase {
    private let account = CloudAccount(accessToken: "fixture", expiresIn: 60, accountId: "test", email: "")
    private let session = #"{"upload_id":"one","offset":2,"chunk_size":2}"#

    private func client(_ reply: @escaping (URLRequest) -> UploadProtocol.Reply) -> Cloud {
        UploadProtocol.reply = reply
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadProtocol.self]
        return Cloud(configuration: config)
    }

    private func upload(_ cloud: Cloud, progress: (String) -> Void = { _ in }) async throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        try Data(0..<8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await cloud.upload(file, title: "Test", recordedAt: nil, distinguishSpeakers: true,
                                      account: account, progress: progress)
    }

    func testResumeAfterLostRequestAndLostReply() async throws {
        var offsets: [String] = []
        var stages: [String] = []
        var prepares = 0, finishes = 0
        let cloud = client { [session] request in
            switch request.url!.path {
            case "/api/v1/uploads":
                prepares += 1
                return prepares == 1 ? .http(503, "{}") : .http(200, session)
            case "/api/v1/uploads/one":
                XCTAssertEqual(request.httpMethod, "PATCH")
                offsets.append(request.value(forHTTPHeaderField: "Upload-Offset") ?? "")
                // Блок 2 не дошёл. Блок 4 принят, но ответ потерян.
                // Повтор того же PATCH узнаёт подтверждённое смещение через 409.
                switch offsets.count {
                case 1: return .lost(.timedOut)
                case 2: return .http(200, #"{"offset":4}"#)
                case 3: return .lost(.networkConnectionLost)
                case 4: return .http(409, #"{"offset":6}"#)
                default: return .http(200, #"{"offset":8}"#)
                }
            case "/api/v1/uploads/one/finish":
                finishes += 1
                return finishes == 1 ? .lost(.timedOut) : .http(200, #"{"job_id":"one"}"#)
            default:
                XCTFail("Неожиданный запрос")
                return .http(400, "{}")
            }
        }
        let result = try await upload(cloud) { stages.append($0) }
        XCTAssertEqual(result, "one")
        XCTAssertEqual(prepares, 2)
        XCTAssertEqual(offsets, ["2", "2", "4", "4", "6"])
        XCTAssertEqual(finishes, 2)
        XCTAssertEqual(stages.first, "Начинаем отправку аудио")
        XCTAssertTrue(stages.contains("25% · Отправляем аудио · повтор 1 из 3"))
        XCTAssertTrue(stages.contains("50% · Отправляем аудио · повтор 1 из 3"))
        XCTAssertTrue(stages.contains("100% · Завершаем отправку аудио · повтор 1 из 3"))
    }

    func testRetryBudget() async {
        var count = 0
        let cloud = client { _ in count += 1; return .lost(.timedOut) }
        do { _ = try await upload(cloud); XCTFail("Ожидался тайм-аут") }
        catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        XCTAssertEqual(count, 4)
    }

    func testBusyQueueRetriesOnlyFinish() async throws {
        // Передача уже завершена. Пока нет места в очереди, сервер хранит
        // принятые блоки. Для постановки задания достаточно повторить finish.
        var paths: [String] = []
        let cloud = client { request in
            paths.append(request.url!.path)
            switch paths.count {
            case 1: return .http(200, #"{"upload_id":"one","offset":8,"chunk_size":2}"#)
            case 2: return .http(429, #"{"code":"queue_full"}"#)
            default: return .http(200, #"{"job_id":"one"}"#)
            }
        }
        let result = try await upload(cloud)
        XCTAssertEqual(result, "one")
        XCTAssertEqual(paths, ["/api/v1/uploads", "/api/v1/uploads/one/finish", "/api/v1/uploads/one/finish"])
    }

    func testCancellationStopsBackoff() async {
        var count = 0
        let cloud = client { _ in count += 1; return .lost(.networkConnectionLost) }
        let task = Task {
            try await upload(cloud) { stage in
                if stage.contains("повтор") { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await task.value; XCTFail("Отмена проигнорирована") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(count, 1)
    }

    func testPermanentErrorsAndStaleOffsetStopImmediately() async {
        for reply in [UploadProtocol.Reply.http(401, "{}"), .http(413, "{}"), .http(429, "{}"),
                      .http(409, #"{"offset":2}"#), .lost(.serverCertificateUntrusted)] {
            var count = 0
            let cloud = client { [session] _ in
                count += 1
                return count == 1 ? .http(200, session) : reply
            }
            do { _ = try await upload(cloud); XCTFail("Ожидалась ошибка") }
            catch { XCTAssertEqual(count, 2) }
        }
    }

    func testPaidStartIsNeverRepeated() async {
        var paths: [String] = []
        let cloud = client { request in
            paths.append(request.url!.path)
            return .lost(.timedOut)
        }
        do {
            try await cloud.start("one", account: account, dictionary: .init(hints: "", spelling: ""))
            XCTFail("Ожидался тайм-аут")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        XCTAssertEqual(paths, ["/api/v1/macos/jobs/one/start"])
    }

    func testJobShowsOnlyAvailableEstimate() async throws {
        let replies = [
            #"{"job_id":"one","state":"queued","message":"Файл в очереди","queue_position":2,"finish_seconds":15}"#,
            #"{"job_id":"one","state":"running","message":"47% · Распознаём речь · осталось около 12 мин","progress_percent":47,"stage_progress_percent":94,"duration_ms":5400000,"finish_seconds":700}"#,
            #"{"job_id":"one","state":"running","message":"62% · Размечаем говорящих","progress_percent":62,"finish_seconds":null}"#,
            #"{"job_id":"one","state":"running","duration_ms":600000,"message":"Распознаём речь","finish_seconds":65.2}"#,
            #"{"job_id":"one","state":"running","duration_ms":8100000,"message":"Распознаём речь","finish_seconds":3650}"#,
            #"{"job_id":"one","state":"running","message":"Распознаём речь"}"#
        ]
        var index = 0
        let cloud = client { _ in
            defer { index += 1 }
            return .http(200, replies[index])
        }
        for expected in ["Файл в очереди · место 2 · до проверки файла около 15 с",
                         "47% · Распознаём речь · осталось около 12 мин",
                         "62% · Размечаем говорящих",
                         "Распознаём речь · до готовности около 2 мин",
                         "Распознаём речь · до готовности около 1 ч 1 мин",
                         "Распознаём речь · уточняем время обработки"] {
            let job = try await cloud.job("one", account: account)
            XCTAssertEqual(job.progressMessage, expected)
        }
    }
}
