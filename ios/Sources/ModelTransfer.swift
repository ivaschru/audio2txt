import CryptoKit
import Foundation

/// Адреса и контрольные суммы всегда берём из установленной сборки. На диск
/// попадает только выбор пользователя и список хешей для исходного прогресса.
struct ModelTransfer: Sendable {
    let destination: URL
    let sha256: String
    let size: Int64
    let primary: URL
    let mirror: URL

    var installed: Bool { Self.installed(at: destination, sha256: sha256) }

    static func installed(at destination: URL, sha256: String) -> Bool {
        FileManager.default.fileExists(atPath: destination.path) &&
            (try? String(contentsOf: destination.appendingPathExtension("sha256"), encoding: .utf8)) == sha256
    }

    // При принудительном закрытии iOS отменяет фоновые задачи и не обязана
    // выдавать resumeData. Завершённые диапазоны переживают даже такой выход.
    // Имя по SHA исключает смешивание версий весов при обновлении приложения.
    var staging: URL { destination.deletingLastPathComponent().appending(path: ".\(sha256).parts") }

    func parts(mirrored: Bool) -> [Part] {
        // У зеркала с перенаправлениями поддержка Range может отличаться.
        // При отказе основного источника проверяем одну полную копию с зеркала.
        let step: Int64 = mirrored ? size : 16 * 1024 * 1024
        return stride(from: Int64(0), to: size, by: Int(step)).map {
            Part(model: self, start: $0, count: min(step, size - $0), mirrored: mirrored)
        }
    }

    struct Part: Sendable {
        let model: ModelTransfer
        let start: Int64
        let count: Int64
        let mirrored: Bool

        var name: String { mirrored ? "mirror" : "\(start)-\(count)" }
        var path: URL { model.staging.appending(path: name) }
        var key: String { "\(model.sha256).\(name)" }

        var request: URLRequest {
            var request = URLRequest(url: mirrored ? model.mirror : model.primary)
            if count < model.size {
                request.setValue("bytes=\(start)-\(start + count - 1)", forHTTPHeaderField: "Range")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            }
            return request
        }

        func accept(_ temporary: URL, response: URLResponse?) throws {
            // URLSession считает успешным и HTTP-ответ с ошибкой. Не склеиваем
            // HTML, полный ответ на Range или байты по другому смещению.
            let http = response as? HTTPURLResponse
            let expected = "bytes \(start)-\(start + count - 1)/\(model.size)"
            let valid = count == model.size ? http?.statusCode == 200 :
                http?.statusCode == 206 && http?.value(forHTTPHeaderField: "Content-Range") == expected
            guard valid, try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(count) else {
                throw AppError.message("Сервер не отдал файл \(model.destination.lastPathComponent).")
            }
            // Временный URL действителен только до выхода из метода делегата.
            try FileManager.default.moveItem(at: temporary, to: path)
        }
    }

    struct ChecksumMismatch: LocalizedError {
        let name: String
        var errorDescription: String? { "Контрольная сумма \(name) не совпала." }
    }

    /// Один проход по частям одновременно собирает и проверяет файл.
    /// У каждой попытки собственный выход, чтобы отменённая проверка не могла
    /// опубликовать или удалить результат немедленного повторного запуска.
    func assemble(mirrored: Bool) throws -> URL {
        let output = staging.appending(path: UUID().uuidString)
        try Data().write(to: output)
        do {
            let sink = try FileHandle(forWritingTo: output)
            defer { try? sink.close() }
            var hash = SHA256()
            for part in parts(mirrored: mirrored) {
                let source = try FileHandle(forReadingFrom: part.path)
                defer { try? source.close() }
                while let data = try source.read(upToCount: 1024 * 1024), !data.isEmpty {
                    try Task.checkCancellation()
                    hash.update(data: data)
                    try sink.write(contentsOf: data)
                }
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
                throw ChecksumMismatch(name: destination.lastPathComponent)
            }
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    func publish(_ checked: URL) throws {
        let files = FileManager.default
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: checked)
        } else {
            try files.moveItem(at: checked, to: destination)
        }
        try sha256.write(to: destination.appendingPathExtension("sha256"), atomically: true, encoding: .utf8)
        try? files.removeItem(at: staging)
    }
}
