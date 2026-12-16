import Foundation
import Network

/// A short-lived loopback origin lets WebKit run the same workers as the
/// browser. It serves only a signed asset or an explicit model/recording URL
/// and streams files in blocks, including the model worker's Range requests.
final class EngineLocalServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ru.audio2txt.engine-origin")
    private let listener: NWListener
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let token = UUID().uuidString
    private let resources: URL
    private let asset: @Sendable (String) -> URL?
    private let audio: URL?
    private let panel: URL?

    // Панель использует тот же локальный сервер и подписанный движок.
    // Она получает только четыре файла GigaAM, без доступа к записям.
    init(resources: URL, audio: URL? = nil, panel: URL? = nil,
         asset: @escaping @Sendable (String) -> URL?) throws {
        self.resources = resources
        self.asset = asset
        self.panel = panel
        self.audio = audio
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<URL, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { ready.resume(throwing: CancellationError()); return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    if let port = self.listener.port {
                        ready.resume(returning: URL(string: "http://127.0.0.1:\(port.rawValue)/\(self.token)/")!)
                    } else { ready.resume(throwing: URLError(.cannotConnectToHost)) }
                case .failed(let error):
                    self.listener.stateUpdateHandler = nil
                    ready.resume(throwing: error)
                case .cancelled:
                    self.listener.stateUpdateHandler = nil
                    ready.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.async {
            self.listener.cancel()
            for connection in self.connections.values { connection.cancel() }
            self.connections.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        connections[ObjectIdentifier(connection)] = connection
        connection.start(queue: queue)
        receive(connection, bytes: Data())
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    private func receive(_ connection: NWConnection, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            guard let self else { connection.cancel(); return }
            let request = bytes + (data ?? Data())
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(connection, header: String(decoding: request[..<end.lowerBound], as: UTF8.self))
            } else if done || error != nil || request.count >= 16_384 {
                self.close(connection)
            } else {
                self.receive(connection, bytes: request)
            }
        }
    }

    private func respond(_ connection: NWConnection, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, parts[0] == "GET" else {
            sendStatus(connection, "405 Method Not Allowed")
            return
        }
        guard let target = parts[1].split(separator: "?", maxSplits: 1).first else {
            sendStatus(connection, "400 Bad Request")
            return
        }
        let path = String(target)
        let origin = "/\(token)/"
        let privatePage = path == origin
        let headers = lines.dropFirst().compactMap { line -> (String, String)? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        let permitted = headers.first { $0.0 == "cookie" }?.1.split(separator: ";")
            .contains { $0.trimmingCharacters(in: .whitespaces) == "engine-\(token)=1" } == true
        guard privatePage || permitted else { sendStatus(connection, "404 Not Found"); return }

        let assetPrefix = "/audio/local-assets/"
        let file: URL
        var compressedModule = false
        if privatePage {
            file = (panel ?? resources).appending(path: "index.html")
        } else if let audio, path == origin + "recording" {
            file = audio
        } else if path.hasPrefix(assetPrefix) {
            let relative = String(path.dropFirst(assetPrefix.count))
            // Serves signed resources in a folder and an allowlist of model
            // names; never resolves a path supplied by another origin.
            guard !relative.isEmpty, relative.split(separator: "/").allSatisfy({
                !$0.hasPrefix(".") && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
            }) else { sendStatus(connection, "404 Not Found"); return }
            // В компактной сборке WebKit запрашивает тот же URL. Отдаём
            // подписанный gzip из пакета напрямую. Записи и загруженные
            // модели по-прежнему читаются без изменения их байтов.
            // WebGPU и разбор графа доступны только из подписанной панели.
            // Веса поступают из той же общей папки, что и для WebAssembly.
            let scripts = ["panel.js", "phrase.js", "giga-graph.js", "giga-gpu.js", "giga-kernels.js"]
            let directory = scripts.contains(relative) ? (panel ?? resources) : resources
            let resource = directory.appending(path: relative)
            if relative.hasSuffix(".wasm"),
               FileManager.default.fileExists(atPath: resource.appendingPathExtension("gz").path) {
                file = resource.appendingPathExtension("gz")
                compressedModule = true
            } else {
                file = asset(relative) ?? resource
            }
        } else {
            sendStatus(connection, "404 Not Found"); return
        }
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])).flatMap({
            $0.isRegularFile == true ? $0.fileSize : nil
        }), let input = try? FileHandle(forReadingFrom: file) else {
            sendStatus(connection, "404 Not Found")
            return
        }
        var head = "200 OK"
        var start = 0
        var length = size
        var extra = privatePage ? "Set-Cookie: engine-\(token)=1; Path=/; SameSite=Strict; HttpOnly\r\n" : ""
        // Сжатый модуль загружается целиком. Смещения в исходном WASM
        // неприменимы к gzip, поэтому для него всегда отвечаем полным 200.
        if compressedModule {
            extra += "Content-Encoding: gzip\r\n"
        } else if let range = headers.first(where: { $0.0 == "range" })?.1 {
            let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard range.hasPrefix("bytes="), bounds.count == 2, let first = Int(bounds[0]),
                  let last = Int(bounds[1]), first >= 0, last >= first, last < size else {
                try? input.close()
                sendStatus(connection, "416 Range Not Satisfiable")
                return
            }
            head = "206 Partial Content"
            start = first
            length = last - first + 1
            extra += "Content-Range: bytes \(first)-\(last)/\(size)\r\n"
        }
        try? input.seek(toOffset: UInt64(start))
        let mime: String
        let ext = compressedModule ? "wasm" : file.pathExtension
        switch privatePage || path.hasPrefix(assetPrefix) ? ext : "" {
        case "html": mime = "text/html; charset=utf-8"
        case "wasm": mime = "application/wasm"
        case "js", "mjs": mime = "text/javascript; charset=utf-8"
        default: mime = "application/octet-stream"
        }
        let ranges = compressedModule ? "none" : "bytes"
        let response = "HTTP/1.1 \(head)\r\nContent-Type: \(mime)\r\nContent-Length: \(length)\r\n"
            + "Connection: close\r\nCache-Control: no-store\r\nAccept-Ranges: \(ranges)\r\n\(extra)\r\n"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { try? input.close(); connection.cancel(); return }
            self.stream(connection, input: input, remaining: length)
        })
    }

    private func stream(_ connection: NWConnection, input: FileHandle, remaining: Int) {
        guard remaining > 0, let chunk = try? input.read(upToCount: min(remaining, 256 * 1024)),
              !chunk.isEmpty else { try? input.close(); close(connection); return }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                try? input.close()
                self?.close(connection)
                return
            }
            self.stream(connection, input: input, remaining: remaining - chunk.count)
        })
    }

    private func sendStatus(_ connection: NWConnection, _ status: String) {
        connection.send(content: Data("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                        completion: .contentProcessed { [weak self] _ in self?.close(connection) })
    }
}
