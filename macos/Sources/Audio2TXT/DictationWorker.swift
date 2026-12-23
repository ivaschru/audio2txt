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
    private var child: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffered = Data()

    init(models: URL, script: URL) {
        self.models = models
        self.script = script
    }

    func warm(hints: String, spelling: String, smart: Bool, _ done: @escaping (Result<Void, Error>) -> Void) {
        perform({
            try self.open()
            let request = SessionStart(start: .init(hints: hints, spelling: spelling, smart: smart))
            guard try self.exchange(request).ready == true else { throw Self.disconnected }
        }, done)
    }

    func recognize(_ chunk: DictationChunk, done: @escaping (Result<String, Error>) -> Void) {
        perform({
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

    private func perform<T>(_ action: @escaping () throws -> T, _ done: @escaping (Result<T, Error>) -> Void) {
        queue.async {
            let result = Result { try action() }
            if case .failure = result { self.close() }
            DispatchQueue.main.async { done(result) }
        }
    }

    private func open() throws {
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
        try process.run()
        child = process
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
        child = nil
        buffered.removeAll(keepingCapacity: false)
    }

    private static var disconnected: AppError {
        .message("Локальная модель диктовки завершила работу.")
    }
}
