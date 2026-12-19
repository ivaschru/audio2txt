import AppKit
import CryptoKit
import Security

struct CloudDocument: Decodable {
    let entry: CloudEntry
    let document: Transcript?
    var original: Transcript? = nil
    var preview: Transcript? = nil
}

struct CloudAccount: Codable {
    let accessToken: String
    let expiresIn: Int
    let accountId: String
    let email: String
}

struct CloudBalance: Decodable {
    let availableTime: String
    let availableKopecks: Int?

    var displayTime: String {
        // Кабинет сам округляет время, вплоть до «меньше 1 с». Вставляем
        // узкий неразрывный пробел перед каждой тройкой цифр в числе минут.
        // Уже сгруппированные минуты и остаток секунд остаются как пришли.
        availableTime.replacingOccurrences(of: #"(?<=\d)(?=(?:\d{3})+ мин\b)"#,
                                           with: "\u{202F}", options: .regularExpression)
    }
}

struct CloudJob: Decodable {
    let jobId: String
    let state: String
    let message: String
    let priceKopecks: Int?
    let shortageKopecks: Int?
    let queuePosition: Int?
    let finishSeconds: Double?
    let durationMs: Int?
    let progressPercent: Int?

    var progressMessage: String {
        // При наличии процента сервер уже собрал строку с этапом и доступной
        // оценкой для всех клиентов. Не повторяем время и не вычисляем долю
        // по таймеру. В очереди и при ответе старого сервера остаётся
        // отдельная оценка по finish_seconds.
        if state == "running", progressPercent != nil, !message.isEmpty { return message }
        var parts = [message.isEmpty ? "Расшифровываем в облаке…" : message]
        if state == "queued", let queuePosition { parts.append("место \(queuePosition)") }
        if let finishSeconds {
            let target = durationMs == nil ? "до проверки файла" : "до готовности"
            parts.append("\(target) \(Self.estimate(finishSeconds))")
        } else if state == "running" || state == "queued" {
            parts.append(state == "queued" ? "уточняем время ожидания" : "уточняем время обработки")
        }
        return parts.joined(separator: " · ")
    }

    // Такое же округление, как в личном кабинете. Даже при частом
    // обновлении статуса оценка не выглядит точным обратным отсчётом.
    private static func estimate(_ seconds: Double) -> String {
        if seconds < 5 { return "меньше 5 с" }
        if seconds <= 55 { return "около \(Int(ceil(seconds / 5)) * 5) с" }
        let minutes = Int(ceil(seconds / 60))
        let hours = minutes / 60
        let rest = minutes % 60
        if hours == 0 { return "около \(rest) мин" }
        return rest == 0 ? "около \(hours) ч" : "около \(hours) ч \(rest) мин"
    }
}

struct HTTPFailure: LocalizedError {
    let status: Int
    let message: String
    let code: String?
    var errorDescription: String? { message }

    // У /start пока нет отдельного кода для нехватки средств. Такой же
    // статус 409 возвращается при занятой очереди и истёкшем задании.
    var isBalanceRejection: Bool {
        status == 402 || (status == 409 && message == "Недостаточно средств на балансе.")
    }
}

@MainActor
final class Cloud {
    private static let defaultOrigin = "https://audio2txt.ru"
    // A launch argument lets the exact same build run against the isolated server
    // during development. Production traffic always uses the canonical HTTPS origin.
    let origin: URL
    private let session: URLSession
    private let client = "audio2txt-mac"
    private let callback = "ru.audio2txt.macos:/oauth/callback"
    private var pendingLogin: (state: String, verifier: String)?

    init(configuration: URLSessionConfiguration = .ephemeral) {
        let local = UserDefaults.standard.string(forKey: "testCloudPort").flatMap(UInt16.init)
        origin = URL(string: local.map { "http://127.0.0.1:\($0)" } ?? Self.defaultOrigin)!
        // The API is bearer-only. Keep its cookies and caches independent from
        // the system browser and disable redirects so credentials stay on this origin.
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 80
        session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    private var keychain: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "ru.audio2txt.macos.oauth",
         kSecAttrAccount as String: origin.absoluteString]
    }

    func restore() -> CloudAccount? {
        var query = keychain
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? decoder().decode(CloudAccount.self, from: data)
    }

    func forget() throws {
        pendingLogin = nil
        let status = SecItemDelete(keychain as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppError.message("Не удалось удалить сеанс из Связки ключей (\(status)).")
        }
    }

    private func persist(_ account: CloudAccount) throws {
        let data = try JSONEncoder().encode(account)
        let fields = [kSecValueData as String: data]
        var status = SecItemUpdate(keychain as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(keychain.merging(fields) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw AppError.message("Не удалось сохранить сеанс в Связке ключей (\(status)).")
        }
    }

    func beginSignIn(openBrowser: (URL) -> Bool = { NSWorkspace.shared.open($0) }) throws {
        let state = try randomToken()
        let verifier = try randomToken()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var url = URLComponents(url: url("/api/v1/macos/authorize"), resolvingAgainstBaseURL: false)!
        url.queryItems = ["response_type": "code", "client_id": client, "redirect_uri": callback, "state": state,
                          "code_challenge": challenge, "code_challenge_method": "S256", "browser_handoff": "1"].map {
            URLQueryItem(name: $0.key, value: $0.value)
        }
        // Launch Services opens the ordinary browser. A new click supersedes
        // an abandoned tab, so waiting for the browser never locks the UI.
        pendingLogin = (state, verifier)
        if !openBrowser(url.url!) {
            pendingLogin = nil
            throw AppError.message("Не удалось открыть браузер для входа в Audio2TXT.")
        }
    }

    func finishSignIn(_ result: URL) async throws -> CloudAccount? {
        guard let pending = pendingLogin,
              var response = URLComponents(url: result, resolvingAgainstBaseURL: false) else { return nil }
        let values = response.queryItems ?? []
        response.query = nil
        // A custom URL scheme can be opened by any web page. Only the exact
        // redirect and state for this in-memory attempt may redeem a code.
        guard response.string == callback,
              values.first(where: { $0.name == "state" })?.value == pending.state else { return nil }
        pendingLogin = nil
        if values.first(where: { $0.name == "error" })?.value == "access_denied" { return nil }
        guard let code = values.first(where: { $0.name == "code" })?.value else {
            throw AppError.message("Сайт Audio2TXT не вернул код входа.")
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "client_id": client, "grant_type": "authorization_code", "redirect_uri": callback,
            "code": code, "code_verifier": pending.verifier
        ])
        let account: CloudAccount = try await send("/api/v1/macos/token", method: "POST", data: data)
        try persist(account)
        return account
    }

    func revoke(_ account: CloudAccount) async throws {
        struct Result: Decodable { let ok: Bool }
        let _: Result = try await send("/api/v1/macos/revoke", method: "POST", account: account)
    }

    func balance(account: CloudAccount) async throws -> CloudBalance {
        try await send("/api/v1/balance", account: account)
    }

    func changes(account: CloudAccount, cursor: String?) async throws -> LibraryChanges {
        try await LibraryChanges.read(cursor: cursor, includeRecordings: true) { path in
            try await self.send(path, account: account)
        }
    }

    func document(_ id: String, account: CloudAccount) async throws -> CloudDocument {
        try await send("/api/v1/macos/library/\(id)?cards=1&includeOriginal=1", account: account)
    }

    func saveRecording(id: UUID, title: String, duration: Int, recordedAt: Double?,
                       account: CloudAccount) async throws -> CloudEntry {
        struct Card: Encodable {
            let title: String
            let duration: Int
            let recordedAt: Double?
            let sourceClient = "macOS"
        }
        let card = Card(title: title, duration: duration, recordedAt: recordedAt)
        return try await send("/api/v1/macos/recordings/\(id.uuidString.lowercased())", method: "PUT",
                              data: JSONEncoder().encode(card), account: account)
    }

    func linkTranscription(_ job: String, to card: String, preview: Bool, account: CloudAccount) async throws {
        struct Link: Encodable { let jobId: String; let preview: Bool }
        struct Receipt: Decodable { let ok: Bool }
        let _: Receipt = try await send("/api/v1/macos/library/\(card)/processing", method: "POST",
                                       data: JSONEncoder().encode(Link(jobId: job, preview: preview)), account: account)
    }

    func download(_ id: String, account: CloudAccount) async throws -> URL {
        let request = makeRequest("/api/v1/macos/library/\(id)/audio", account: account)
        let (temporary, response) = try await session.download(for: request)
        try check(response, data: nil)
        let safe = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        try FileManager.default.moveItem(at: temporary, to: safe)
        return safe
    }


    // У старой записи мог измениться текст в веб-редакторе. Дополняем
    // только дату по идентификатору задания, без повторного PUT текста.
    func setRecordedAt(_ recordedAt: Double, for id: String, account: CloudAccount) async throws -> CloudEntry {
        let data = try JSONEncoder().encode(["recordedAt": recordedAt])
        return try await send("/api/v1/macos/library/\(id)/recorded-at", method: "PATCH", data: data, account: account)
    }

    func job(_ id: String, account: CloudAccount) async throws -> CloudJob {
        try await send("/api/v1/jobs/\(id)", account: account)
    }

    func start(_ id: String, account: CloudAccount, dictionary: TranscriptionDictionary) async throws {
        struct Result: Decodable { let ok: Bool }
        let _: Result = try await send("/api/v1/macos/jobs/\(id)/start", method: "POST",
                                       data: dictionary.cloudStartBody(), account: account)
    }

    // Только протокол передачи поддерживает повтор каждого шага. Общий send
    // и платный /start не должны повторять запрос при потере ответа.
    private static func canRetryUpload(_ error: Error) -> Bool {
        if let http = error as? HTTPFailure {
            return [408, 500, 502, 503, 504].contains(http.status)
                || (http.status == 429 && http.code == "queue_full")
        }
        guard let url = error as? URLError else { return false }
        switch url.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    func upload(_ file: URL, title: String, recordedAt: Double?, distinguishSpeakers: Bool,
                account: CloudAccount, progress: (String) -> Void) async throws -> String {
        struct Upload: Decodable { let uploadId: String; let offset: Int; let chunkSize: Int }
        struct Offset: Decodable { let offset: Int }
        struct Finished: Decodable { let jobId: String }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let fingerprint = try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash = SHA256()
            while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty { hash.update(data: block) }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
        var metadata: [String: Any] = [
            "name": String(title.prefix(140)) + "." + file.pathExtension,
            "size": size, "fingerprint": fingerprint, "speakers": distinguishSpeakers
        ]
        if let recordedAt { metadata["recordedAt"] = recordedAt }
        let fields = try JSONSerialization.data(withJSONObject: metadata)
        // Отсчёт начинается заново для каждого подтверждённого блока. Число
        // повторов ограничено и при полном обрыве связи, и при занятой очереди.
        func transfer<T>(_ stage: String, operation: () async throws -> T) async throws -> T {
            let delays = [1, 2, 4]
            var retries = 0
            progress(stage)
            while true {
                try Task.checkCancellation()
                do { return try await operation() }
                catch {
                    guard retries < delays.count, Self.canRetryUpload(error) else { throw error }
                    let delay = delays[retries]
                    retries += 1
                    progress("\(stage) · повтор \(retries) из \(delays.count)")
                    try await Task.sleep(for: .seconds(delay))
                }
            }
        }

        // Повтор с тем же отпечатком и метаданными возвращает незавершённую
        // передачу и количество уже принятых байтов, в том числе после перезапуска.
        let upload: Upload = try await transfer("Начинаем отправку звука") {
            try await send("/api/v1/uploads", method: "POST", data: fields, account: account)
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var offset = upload.offset
        while offset < size {
            try handle.seek(toOffset: UInt64(offset))
            guard let block = try handle.read(upToCount: min(size - offset, upload.chunkSize)), !block.isEmpty else {
                throw AppError.message("Файл изменился во время отправки.")
            }
            var request = makeRequest("/api/v1/uploads/\(upload.uploadId)", method: "PATCH", account: account)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(String(offset), forHTTPHeaderField: "Upload-Offset")
            request.httpBody = block
            // Если ответ потерян после записи байтов, сервер ответит 409
            // с актуальным смещением. Не меняем ни тело, ни Upload-Offset
            // до подтверждения, иначе можно пропустить или продублировать звук.
            let percent = Int(Double(offset) / Double(size) * 100)
            let current: Offset = try await transfer("\(percent)% · Отправляем звук") {
                let (data, response) = try await session.data(for: request)
                if (response as? HTTPURLResponse)?.statusCode == 409,
                   let server = try? decoder().decode(Offset.self, from: data) {
                    return server
                }
                try check(response, data: data)
                return try decoder().decode(Offset.self, from: data)
            }
            guard current.offset > offset, current.offset <= size else {
                throw AppError.message("Сервер не подтвердил следующий блок. Повторите отправку.")
            }
            offset = current.offset
        }
        // Повтор /finish для того же uploadId возвращает то же задание.
        // Полная передача остаётся на сервере и при ответе queue_full.
        let finished: Finished = try await transfer("100% · Завершаем отправку звука") {
            try await send("/api/v1/uploads/\(upload.uploadId)/finish", method: "POST", account: account)
        }
        return finished.jobId
    }

    func editor(_ id: String) -> URL { url("/audio/editor/\(id)") }
    func cabinet() -> URL { url("/audio/library") }
    func buyMinutes() -> URL { url("/audio/wallet/buy") }

    private func makeRequest(_ path: String, method: String = "GET", account: CloudAccount?) -> URLRequest {
        var request = URLRequest(url: url(path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let account { request.setValue("Bearer \(account.accessToken)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func url(_ path: String) -> URL { URL(string: path, relativeTo: origin)!.absoluteURL }

    func send<T: Decodable>(_ path: String, method: String = "GET", data: Data? = nil,
                                    account: CloudAccount? = nil) async throws -> T {
        var request = makeRequest(path, method: method, account: account)
        if let data {
            request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (body, response) = try await session.data(for: request)
        try check(response, data: body)
        do { return try decoder().decode(T.self, from: body) }
        catch { throw AppError.message("Audio2TXT вернул неожиданный ответ. Проверьте версию API.") }
    }

    private func check(_ response: URLResponse, data: Data?) throws {
        guard let http = response as? HTTPURLResponse else { throw AppError.message("Нет ответа Audio2TXT.") }
        guard (200..<300).contains(http.statusCode) else {
            let fields = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let message = switch http.statusCode {
            case 401: "Сеанс Audio2TXT истёк. Войдите снова."
            case 402: fields?["error"] as? String ?? "Недостаточно средств на балансе Audio2TXT."
            case 404: "Запрошенная запись или функция пока недоступна на Audio2TXT."
            default: fields?["error"] as? String ?? "Audio2TXT вернул ошибку \(http.statusCode)."
            }
            throw HTTPFailure(status: http.statusCode, message: message, code: fields?["code"] as? String)
        }
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private func randomToken() throws -> String {
        var buffer = Data(count: 32)
        let result = buffer.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard result == errSecSuccess else { throw AppError.message("Не удалось создать защищённый запрос входа.") }
        return base64URL(buffer)
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
