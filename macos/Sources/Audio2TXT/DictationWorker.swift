import Darwin
import Foundation

/// The serial queue owns the resident child and both pipes. The app can queue
/// a warm-up while the microphone is already recording its first phrase.
final class DictationWorker {
    private struct Request: Encodable {
        let pcm: Data
        let leadingOverlap: Int
        let trailingOverlap: Int
    }

    private struct SessionStart: Encodable {
        struct Dictionary: Encodable {
            let hints: String
            let spelling: String
            let smart: Bool
        }
        let start: Dictionary
    }

    private struct Reply: Decodable {
        var ready: Bool?
        var text: String?
        var error: String?
    }

    private let queue = DispatchQueue(label: "ru.audio2txt.macos.dictation")
    private let models: URL
    private let script: URL
    // Очередь владеет каналами, но может ждать ответа внутри availableData.
    // abort() на главном потоке должен иметь доступ к процессу и в этот момент.
    // Под замком только запуск, смена поколения и отправка сигнала, без I/O
    // по каналам и без ожидания завершения процесса.
    private let lifetime = NSLock()
    private var generation = 0
    private var child: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffered = Data()

    init(models: URL, script: URL) {
        self.models = models
        self.script = script
    }

    func warm(hints: String, spelling: String, smart: Bool, _ done: @escaping (Result<Void, Error>) -> Void) {
        perform({ generation in
            try self.open(generation: generation)
            let request = SessionStart(start: .init(hints: hints, spelling: spelling, smart: smart))
            guard try self.exchange(request).ready == true else { throw Self.disconnected }
        }, done)
    }

    func recognize(_ chunk: DictationChunk, done: @escaping (Result<String, Error>) -> Void) {
        perform({ _ in
            // The serial queue completes warm-up before decoding. A failed
            // worker must never restart partway through and lose the phrase.
            // JSON keeps the exact overlap sample counts with the PCM. Data's
            // standard base64 encoding preserves the private line protocol.
            let pcm = chunk.samples.withUnsafeBytes { Data($0) }
            let request = Request(pcm: pcm, leadingOverlap: chunk.leadingOverlap,
                                  trailingOverlap: chunk.trailingOverlap)
            let response = try self.exchange(request)
            guard let text = response.text else { throw Self.disconnected }
            return text
        }, done)
    }

    func unload() { queue.async { self.close() } }

    func abort() {
        // При ⌘Q AppKit может завершиться сразу после возврата из этого метода.
        // EOF помогает только пока Python читает stdin. Во время распознавания
        // он занят в нативном декодере, поэтому сигнал отправляем синхронно.
        lifetime.withLock {
            generation += 1
            if let child, child.isRunning { child.terminate() }
        }
        unload()
    }

    private func perform<T>(_ action: @escaping (Int) throws -> T, _ done: @escaping (Result<T, Error>) -> Void) {
        let scheduled = lifetime.withLock { generation }
        queue.async {
            let result = Result {
                // Уже поставленные в очередь блоки отменённой диктовки не
                // должны запускать прогрев или отправлять остаток старой фразы.
                guard self.lifetime.withLock({ scheduled == self.generation }) else {
                    throw CancellationError()
                }
                return try action(scheduled)
            }
            if case .failure = result { self.close() }
            DispatchQueue.main.async { done(result) }
        }
    }

    private func open(generation scheduled: Int) throws {
        if child?.isRunning == true { return }
        close()
        let stdin = Pipe()
        let stdout = Pipe()
        let process = Process()
        process.executableURL = models.appendingPathComponent("python/bin/python")
        process.arguments = ["-I", "-B", script.path, models.path]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        // Если отмена пришла во время close(), запуск уже запрещён. Если
        // позже, abort() увидит именно запущенный экземпляр и завершит его.
        try lifetime.withLock {
            guard scheduled == generation else { throw CancellationError() }
            try process.run()
            child = process
        }
        input = stdin.fileHandleForWriting
        // A crash in the model process should become a write error, not
        // SIGPIPE terminating the whole app and any ongoing call recording.
        if let input { _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) }
        output = stdout.fileHandleForReading
        guard try receive().ready == true else { throw Self.disconnected }
    }

    private func exchange(_ request: some Encodable) throws -> Reply {
        guard let input else { throw Self.disconnected }
        var line = try JSONEncoder().encode(request)
        line.append(10)
        try input.write(contentsOf: line)
        return try receive()
    }

    private func receive() throws -> Reply {
        while buffered.firstIndex(of: 10) == nil {
            guard let output else { throw Self.disconnected }
            // Pipe replies are deliberately short. A length-based read can
            // wait for more bytes while Python is already waiting for input.
            let prefix = output.availableData
            guard !prefix.isEmpty else { throw Self.disconnected }
            buffered.append(prefix)
        }
        let newline = buffered.firstIndex(of: 10)!
        let response = try JSONDecoder().decode(Reply.self, from: buffered.prefix(upTo: newline))
        buffered.removeSubrange(...newline)
        if let message = response.error { throw AppError.message(message) }
        return response
    }

    private func close() {
        // EOF asks Python to exit and free the ONNX session. Every actual
        // unload here runs after queued inference finished on this worker.
        try? input?.close()
        try? output?.close()
        if child?.isRunning == true { child?.waitUntilExit() }
        input = nil
        output = nil
        lifetime.withLock { child = nil }
        buffered.removeAll(keepingCapacity: false)
    }

    private static var disconnected: AppError {
        .message("Локальная модель диктовки завершила работу.")
    }
}
