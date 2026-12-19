import Foundation
import UIKit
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

struct CloudJob: Decodable {
    let jobId: String
    let state: String
    let message: String
    let priceKopecks: Int?
}

struct HTTPFailure: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class Cloud {
    private static let defaultOrigin = "https://audio2txt.ru"
    // The browser and native token exchange use the same first-party origin.
    let origin: URL
    private let session: URLSession
    private let client = "audio2txt-ios"
    private let callback = "ru.audio2txt.ios:/oauth/callback"
    private var pendingLogin: (state: String, verifier: String)?
    // Уведомляем библиотеку сразу при ответе, даже если вызывающий код
    // молча обновляет баланс или словарь и не показывает сетевые ошибки.
    var sessionRejected: ((CloudAccount) -> Void)?

    init() {
        origin = URL(string: Self.defaultOrigin)!
        // The API is bearer-only. Keep its cookies and caches independent from
        // the system browser and disable redirects so credentials stay on this origin.
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 80
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    private var keychain: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "ru.audio2txt.ios.oauth",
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
            var added = keychain.merging(fields) { _, value in value }
            added[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(added as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw AppError.message("Не удалось сохранить сеанс в Связке ключей (\(status)).")
        }
    }

    func beginSignIn() throws -> URL {
        let state = try randomToken()
        let verifier = try randomToken()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var url = URLComponents(url: url("/api/v1/macos/authorize"), resolvingAgainstBaseURL: false)!
        url.queryItems = ["response_type": "code", "client_id": client, "redirect_uri": callback, "state": state,
                          "code_challenge": challenge, "code_challenge_method": "S256"].map {
            URLQueryItem(name: $0.key, value: $0.value)
        }
        // В системной сессии iOS сам перехватывает ответ 303 на нашу
        // схему. Промежуточная страница с ручным возвратом здесь не нужна.
        pendingLogin = (state, verifier)
        return url.url!
    }

    func cancelSignIn() {
        pendingLogin = nil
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

    // Send the password only in this request, over the existing ephemeral
    // session. It is never persisted with the bearer token in the Keychain.
    func deleteAccount(_ account: CloudAccount, password: String) async throws -> Bool {
        struct Receipt: Decodable { let ok: Bool; let cleanupPending: Bool }
        let data = try JSONSerialization.data(withJSONObject: ["account_id": account.accountId, "password": password])
        let receipt: Receipt = try await send("/api/v1/macos/account/delete", method: "POST",
                                              data: data, account: account)
        guard receipt.ok else { throw AppError.message("Сервер не подтвердил удаление.") }
        return receipt.cleanupPending
    }

    func revoke(_ account: CloudAccount) async throws {
        struct Result: Decodable { let ok: Bool }
        let _: Result = try await send("/api/v1/macos/revoke", method: "POST", account: account)
    }

    func availableBalanceTime(account: CloudAccount) async throws -> String {
        struct Balance: Decodable { let availableTime: String }
        // Use the cabinet's tariff and rounding, including when a positive
        // balance buys less than one second.
        let balance: Balance = try await send("/api/v1/balance", account: account)
        return balance.availableTime
    }

    func changes(account: CloudAccount, cursor: String?) async throws -> LibraryChanges {
        try await LibraryChanges.read(cursor: cursor, includeRecordings: true) { path in
            try await self.send(path, account: account)
        }
    }

    func document(_ id: String, account: CloudAccount) async throws -> CloudDocument {
        try await send("/api/v1/macos/library/\(id)?cards=1&includeOriginal=1", account: account)
    }

    func saveRecording(id: UUID, title: String, duration: Int, recordedAt: Double?, trashedAt: Date? = nil,
                       account: CloudAccount) async throws -> CloudEntry {
        struct Card: Encodable {
            let title: String
            let duration: Int
            let recordedAt: Double?
            let trashedAt: Double?
            let sourceClient = "iOS"
        }
        let card = Card(title: title, duration: duration, recordedAt: recordedAt, trashedAt: trashedAt?.timeIntervalSince1970)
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
        try check(response, data: nil, account: account)
        let safe = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        try FileManager.default.moveItem(at: temporary, to: safe)
        return safe
    }

    func supplyDate(_ date: Double, for job: String, account: CloudAccount) async throws -> CloudEntry {
        try await send("/api/v1/macos/library/\(job)/recorded-at", method: "PATCH",
                       data: JSONEncoder().encode(["recordedAt": date]), account: account)
    }


    func job(_ id: String, account: CloudAccount) async throws -> CloudJob {
        try await send("/api/v1/jobs/\(id)", account: account)
    }

    func start(_ id: String, account: CloudAccount, dictionary: TranscriptionDictionary) async throws {
        struct Result: Decodable { let ok: Bool }
        let _: Result = try await send("/api/v1/macos/jobs/\(id)/start", method: "POST",
                                       data: dictionary.cloudStartBody(), account: account)
    }

    func upload(_ file: URL, title: String, recordedAt: Double?, distinguishSpeakers: Bool, account: CloudAccount, progress: (Double) -> Void) async throws -> String {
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
        metadata["recordedAt"] = recordedAt
        let fields = try JSONSerialization.data(withJSONObject: metadata)
        let upload: Upload = try await send("/api/v1/uploads", method: "POST", data: fields, account: account)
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
            let (data, response) = try await session.data(for: request)
            let current: Offset
            if (response as? HTTPURLResponse)?.statusCode == 409, let server = try? decoder().decode(Offset.self, from: data) {
                current = server
            } else {
                try check(response, data: data, account: account)
                current = try decoder().decode(Offset.self, from: data)
            }
            guard current.offset > offset, current.offset <= size else {
                throw AppError.message("Сервер не подтвердил следующий блок. Повторите отправку.")
            }
            offset = current.offset
            progress(Double(offset) / Double(size))
        }
        let finished: Finished = try await send("/api/v1/uploads/\(upload.uploadId)/finish", method: "POST", account: account)
        return finished.jobId
    }

    func editor(_ id: String) -> URL { url("/audio/editor/\(id)") }
    func cabinet() -> URL { url("/audio/library") }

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
        try check(response, data: body, account: account)
        do { return try decoder().decode(T.self, from: body) }
        catch { throw AppError.message("Audio2TXT вернул неожиданный ответ. Проверьте версию API.") }
    }

    func check(_ response: URLResponse, data: Data?, account: CloudAccount?) throws {
        guard let http = response as? HTTPURLResponse else { throw AppError.message("Нет ответа Audio2TXT.") }
        guard (200..<300).contains(http.statusCode) else {
            // Обмен кода входа не использует действующий сеанс. Ошибки
            // пароля (403), шлюза и сети также не означают отзыв доступа.
            if http.statusCode == 401, let account { sessionRejected?(account) }
            let fields = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let message = switch http.statusCode {
            case 401: account == nil ? "Не удалось войти в Audio2TXT. Попробуйте снова." : "Сеанс Audio2TXT завершён. Войдите снова."
            case 404: "Запрошенная запись или функция пока недоступна на Audio2TXT."
            default: fields?["error"] as? String ?? "Audio2TXT вернул ошибку \(http.statusCode)."
            }
            throw HTTPFailure(status: http.statusCode, message: message)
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

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
