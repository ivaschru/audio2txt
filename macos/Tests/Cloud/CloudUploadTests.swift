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
        XCTAssertTrue(stages.contains("25% · Отправляем звук · повтор 1 из 3"))
        XCTAssertTrue(stages.contains("50% · Отправляем звук · повтор 1 из 3"))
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

// Проверяем весь обмен с временной библиотекой. URLProtocol перехватывает
// также баланс и профиль, поэтому тест не зависит от входа и доступности сети.
extension CloudUploadTests {
    private var tail: Transcript {
        Transcript(speakers: ["a": "Анна"], cues: [
            .init(start: 100, end: 210, speaker: "a", text: "Начало."),
            .init(start: 978, end: 1011, speaker: "a", text: "Конец.")
        ])
    }

    private func queuedCard() -> Item {
        var row = Item(title: "Первая", duration: 1.011, audioFile: "mix.m4a", sourceAccountID: account.accountId)
        row.links[account.accountId] = .init(id: "one", version: 1, audio: false,
                                             documentVersion: 0, hasTranscript: false)
        row.offerRecognition(tail, key: account.accountId)
        return row
    }

    private func library(_ root: URL, rows: [Item],
                         balance: @escaping () -> UploadProtocol.Reply = { .http(200, #"{"availableTime":"5 мин"}"#) },
                         reply: @escaping (URLRequest) -> UploadProtocol.Reply) throws -> Library {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try JSONEncoder().encode(rows).write(to: root.appendingPathComponent("library.json"))
        let cloud = client { request in
            switch request.url!.lastPathComponent {
            case "balance": return balance()
            case "preferences": return .http(404, "{}") // Сервер без настроек. Не меняем UserDefaults.
            case "library": return .http(200, #"{"entries":[],"removedIds":[],"nextCursor":"a","hasMore":false,"reset":false}"#)
            default: return reply(request)
            }
        }
        return Library(libraryRoot: root, session: (cloud, account))
    }

    private func entry(_ id: String, ready: Bool) -> String {
        #"{"id":"\#(id)","title":"Тест","duration":1000,"created":100,"version":\#(ready ? 2 : 1),"documentVersion":0,"hasTranscript":\#(ready),"audio":false}"#
    }

    private func document(_ id: String) -> String {
        #"{"entry":\#(entry(id, ready: true)),"document":{"speakers":{"a":"Анна"},"cues":[{"start":100,"end":210,"speaker":"a","text":"Начало."},{"start":978,"end":1000,"speaker":"a","text":"Конец."}]}}"#
    }

    func testBalanceGroupsMinutesWithoutChangingServerRounding() {
        for (original, expected) in [
            ("100062 мин", "100\u{202F}062 мин"), ("1234567 мин 56 с", "1\u{202F}234\u{202F}567 мин 56 с"),
            ("1000 мин", "1\u{202F}000 мин"), ("999 мин 1 с", "999 мин 1 с"),
            ("1\u{202F}000 мин", "1\u{202F}000 мин"), ("23 с", "23 с"), ("меньше 1 с", "меньше 1 с")
        ] {
            XCTAssertEqual(CloudBalance(availableTime: original, availableKopecks: nil).displayTime, expected)
        }
    }

    func testTopUpKeepsPricedJobAndRequiresExplicitRetry() async throws {
        // Проверяем два способа узнать о пополнении. Во втором случае
        // отдельный запрос баланса недоступен, но GET задания успешен.
        for status in [409, 402] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            var row = Item(title: "Тест", duration: 60, audioFile: "test.m4a", sourceAccountID: account.accountId)
            row.cloudJobs[account.accountId] = "one"
            var balance = UploadProtocol.Reply.http(200, #"{"available_time":"0 с","available_kopecks":0}"#)
            var shortage = 1200, starts = 0
            let model = try library(root, rows: [row], balance: { balance }) { [self] request in
                switch request.url!.path {
                case "/api/v1/jobs/one":
                    let state = starts == 2 ? "done" : "priced"
                    return .http(200, #"{"job_id":"one","state":"\#(state)","message":"","price_kopecks":1200,"shortage_kopecks":\#(shortage)}"#)
                case "/api/v1/macos/jobs/one/start":
                    starts += 1
                    if starts == 1 { return .http(status, #"{"error":"Недостаточно средств на балансе."}"#) }
                    return .http(200, #"{"ok":true}"#)
                case "/api/v1/macos/library/one": return .http(200, document("one"))
                default:
                    XCTFail("Неожиданный запрос или повторная загрузка аудио: \(request.url!.path)")
                    return .http(404, "{}")
                }
            }
            func waitForRefresh(_ condition: () -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(5)
                while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(condition())
            }
            await model.synchronize()
            await model.cloudTranscribe(try XCTUnwrap(model.activeItem))
            try await waitForRefresh { model.cloudErrors[row.id]?.needsFunds == true }
            XCTAssertTrue(model.needsCloudStart(try XCTUnwrap(model.activeItem)))
            XCTAssertNil(model.activeItem?.cloudStart(for: account.accountId))

            // Сумма почти достаточна, но последней копейки ещё нет.
            balance = .http(200, #"{"available_time":"59 с","available_kopecks":1199}"#)
            await model.synchronize(automatic: true)
            try await waitForRefresh { model.balanceTime == "59 с" }
            XCTAssertEqual(model.cloudErrors[row.id]?.needsFunds, true)
            shortage = 0
            if status == 409 {
                balance = .http(200, #"{"available_time":"1 мин","available_kopecks":1200}"#)
                model.setLibraryVisible(true)
                try await waitForRefresh { model.balanceTime == "1 мин" }
                model.setLibraryVisible(false)
            } else {
                balance = .http(503, "{}")
                await model.synchronize()
            }
            XCTAssertNil(model.cloudErrors[row.id])
            let ready = try XCTUnwrap(model.activeItem)
            XCTAssertTrue(model.needsCloudStart(ready))
            XCTAssertEqual(starts, 1)
            await model.cloudTranscribe(ready)
            try await waitForRefresh { starts == 2 && !model.syncBusy }
            await model.synchronize()
            XCTAssertFalse(model.hasCloudJob(try XCTUnwrap(model.activeItem)))
            XCTAssertEqual(starts, 2)
        }
    }

    func testOtherStartConflictsDoNotOfferPayment() {
        XCTAssertFalse(HTTPFailure(status: 409, message: "Очередь заполнена.", code: "queue_full").isBalanceRejection)
    }

    func testFirstSyncFitsCardAndPreservesOriginal() async throws {
        // В старом индексе отсутствует длительность сервера, в новом она
        // уже известна. Вместе с обоими путями проверяем оба вида запуска.
        for automatic in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            var row = queuedCard()
            if !automatic { row.links[account.accountId]?.durationMs = 1000 }
            var requests = [String]()
            weak var active: Library?
            let model = try library(root, rows: [row]) { [self] request in
                XCTAssertNotNil(active?.syncStartedAt)
                XCTAssertEqual(active?.syncBusy, true)
                XCTAssertEqual(request.url?.lastPathComponent, "one")
                requests.append(request.httpMethod!)
                if request.httpMethod == "PATCH" {
                    do {
                        // URLSession может передать JSON в виде потока.
                        let body: Any
                        if let data = request.httpBody { body = try JSONSerialization.jsonObject(with: data) }
                        else {
                            let stream = try XCTUnwrap(request.httpBodyStream)
                            stream.open()
                            defer { stream.close() }
                            body = try JSONSerialization.jsonObject(with: stream, options: [])
                        }
                        let patch = try XCTUnwrap(body as? [String: Any])
                        XCTAssertEqual(patch["version"] as? Int, 1)
                        let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(patch["document"]))
                        let text = try JSONDecoder().decode(Transcript.self, from: data)
                        XCTAssertEqual(text.cues.map(\.start), [100, 978])
                        XCTAssertEqual(text.cues.map(\.end), [210, 1000])
                        XCTAssertEqual(text.cues.map(\.text), tail.cues.map(\.text))
                        XCTAssertEqual(text.cues.map(\.speaker), tail.cues.map(\.speaker))
                    } catch { XCTFail("Не удалось проверить PATCH: \(error)") }
                    return .http(200, entry("one", ready: true))
                }
                if requests.count == 1 { return .http(200, #"{"entry":\#(entry("one", ready: false))}"#) }
                return .http(200, document("one"))
            }
            active = model
            XCTAssertNil(model.syncStartedAt)
            await model.synchronize(automatic: automatic)
            XCTAssertEqual(requests, automatic ? ["GET", "PATCH", "GET"] : ["PATCH", "GET"])
            XCTAssertNil(model.syncStartedAt)
            XCTAssertFalse(model.syncBusy)
            XCTAssertNil(model.syncProblem)
            let saved = try XCTUnwrap(Library(libraryRoot: root, restoreAccount: false).activeItem)
            XCTAssertNil(saved.sendableEdit(account.accountId))
            XCTAssertNotEqual(saved.history(account.accountId).conflict, true)
            XCTAssertEqual(saved.links[account.accountId]?.durationMs, 1000)
            XCTAssertEqual(saved.localText, tail)
            XCTAssertEqual(saved.workingText(account.accountId)?.cues.last?.end, 1000)
        }
    }

    func testRejectedEditDoesNotBlockAnotherRecording() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var first = queuedCard()
        first.links[account.accountId]?.durationMs = 1000
        let second = Item(title: "Вторая", duration: 1, localText: tail.fittingCard(1000), sourceAccountID: account.accountId)
        var reject = true
        var methods = [String]()
        let model = try library(root, rows: [first, second]) { [self] request in
            methods.append(request.httpMethod!)
            let id = request.url!.lastPathComponent
            switch request.httpMethod {
            case "PATCH":
                XCTAssertEqual(id, "one")
                if reject { return .http(422, #"{"error":"Проверьте реплику."}"#) }
                return .http(200, entry(id, ready: true))
            case "PUT":
                XCTAssertEqual(id, second.id.uuidString.lowercased())
                return .http(200, entry("two", ready: true))
            default: return .http(200, document(id))
            }
        }
        await model.synchronize(automatic: true)
        XCTAssertEqual(methods, ["PATCH", "PUT", "GET"])
        XCTAssertNil(model.syncStartedAt)
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.syncProblem, "Первая — Проверьте реплику.")
        let saved = Library(libraryRoot: root, restoreAccount: false)
        XCTAssertEqual(saved.items.first { $0.id == first.id }?.sendableEdit(account.accountId)?.document, tail)
        XCTAssertEqual(saved.items.first { $0.id == second.id }?.links[account.accountId]?.hasTranscript, true)
        reject = false
        await model.synchronize()
        XCTAssertEqual(methods, ["PATCH", "PUT", "GET", "PATCH", "GET"])
        XCTAssertNil(model.syncProblem)
        XCTAssertNil(model.syncStartedAt)
        XCTAssertFalse(model.syncBusy)
    }

    func testSyncCancellationAndSingleTransfer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let row = queuedCard()
        weak var active: Library?
        var automatic: Task<Void, Never>?
        var methods = [String]()
        let model = try library(root, rows: [row]) { [self] request in
            methods.append(request.httpMethod!)
            XCTAssertEqual(active?.syncBusy, true)
            if let task = automatic {
                // Отмена при сворачивании должна погасить индикатор, не
                // показывая ошибку и не подтверждая неотправленный текст.
                XCTAssertNotNil(active?.syncStartedAt)
                task.cancel()
            } else {
                XCTAssertNil(active?.syncStartedAt)
            }
            if request.httpMethod == "PATCH" { return .http(200, entry("one", ready: true)) }
            if methods.contains("PATCH") { return .http(200, document("one")) }
            return .http(200, #"{"entry":\#(entry("one", ready: false))}"#)
        }
        active = model
        automatic = Task { await model.synchronize(automatic: true) }
        await automatic?.value
        automatic = nil
        XCTAssertEqual(methods, ["GET"])
        XCTAssertNil(model.syncStartedAt)
        XCTAssertNil(model.syncProblem)
        XCTAssertFalse(model.syncBusy)
        XCTAssertEqual(model.activeItem?.sendableEdit(account.accountId)?.document, tail)
        await model.sendText(row)
        XCTAssertEqual(methods, ["GET", "GET", "PATCH", "GET"])
        XCTAssertNil(model.syncStartedAt)
        XCTAssertFalse(model.syncBusy)
        XCTAssertNil(model.activeItem?.sendableEdit(account.accountId))
    }

    func testFittingPreservesWordsAndConcurrentChanges() throws {
        // Полностью вышедшую за край реплику нельзя укоротить до нуля
        // или выбросить. При ошибке она нужна для ручного исправления.
        XCTAssertEqual(tail.fittingCard(978), tail)
        let owner = account.accountId
        let saved = try JSONDecoder().decode(CloudDocument.self, from: Data(document("one").utf8))
        var lostReply = queuedCard()
        lostReply.apply(saved, owner: owner)
        XCTAssertNil(lostReply.sendableEdit(owner))
        XCTAssertNil(lostReply.history(owner).conflict)

        var changed = queuedCard()
        let newText = tail.replacing(1, with: .init(start: 978, end: 1011, speaker: "a", text: "Продолжение."))
        changed.writeText(newText, key: owner)
        changed.apply(saved, owner: owner, sent: tail.fittingCard(1000))
        XCTAssertEqual(changed.sendableEdit(owner)?.document?.cues.last?.text, "Продолжение.")
        XCTAssertNotEqual(changed.history(owner).conflict, true)
    }
}
