import CryptoKit
import Foundation

// Размеры файлов отличаются на порядки. Процент относится к текущему
// файлу, а счётчик учитывает только отсутствующие и непроверенные файлы.
struct ModelActivity: Equatable, Sendable {
    let title: String
    var percent: Int?
    var received: String?

    static func downloading(_ file: String, bytes: Int64, expected: Int64) -> Self {
        if expected > 0 {
            return Self(title: file, percent: min(100, Int(100 * Double(bytes) / Double(expected))))
        }
        // Ответ без Content-Length всё равно показывает, что загрузка идёт.
        return Self(title: file, received: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
    }
}

// У async download(from:delegate:) обработчик завершения принадлежит
// Foundation. didWriteData при таком вызове может вообще не приходить.
// Для каждого запроса создаём отдельного делегата и наблюдаем за самой
// задачей. Единственная запись observation происходит в didCreateTask
// на очереди URLSession. Из callback наружу уходит только значение прогресса.
final class ModelDownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let title: String
    private let updates: AsyncStream<ModelActivity>.Continuation
    private var observation: NSKeyValueObservation?

    init(title: String, updates: AsyncStream<ModelActivity>.Continuation) {
        self.title = title
        self.updates = updates
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.observe(\.countOfBytesReceived) { [title, updates] task, _ in
            updates.yield(.downloading(title, bytes: task.countOfBytesReceived,
                                       expected: task.countOfBytesExpectedToReceive))
        }
    }
}

struct ModelStore: Sendable {
    private struct Weight {
        let file: String
        let sha256: String
        let upstream: String
    }
    private static let recognition: [Weight] = [
        .init(file: "encoder.int8.onnx", sha256: "0d46e94184d9894ccef618cb2a2f9cfe6579a5bb82bb3a8ee2a8f36ecc06154e", upstream: "giga"),
        .init(file: "decoder.onnx", sha256: "556831dbabe2e889d1ec3cfa7e28a3e246ad675fca43639542bd2816a2e88ad2", upstream: "giga"),
        .init(file: "joiner.onnx", sha256: "7f827da91e0663858b729100c6ee729ed6ad767d3d5f558cae2a9eafda77bd37", upstream: "giga"),
        .init(file: "tokens.txt", sha256: "4af4f59269ff664ea6a55838b12fa0cb5e07bd5e019202b4d38b3fbc9275e923", upstream: "giga")
    ]
    // Same ONNX revision as the common Mac/browser engine. The previous
    // native iOS release used a different GGUF. Leave it on disk for existing
    // installs, and keep the already verified GigaAM files in their old paths.
    private static let diarModel = "nemotron-353b6f8"
    private static let diarization: [Weight] = [
        .init(file: "config.json", sha256: "a758bf59867e27a7d92cf7a9149cae6dfc212b408b2ba74bfb87994708a803c5", upstream: ""),
        .init(file: "processor_config.json", sha256: "91726746788a024a2f0f2f699a6c3667f0d74e6a0e9288fc44fe3018e23af68e", upstream: ""),
        .init(file: "model_quantized.onnx", sha256: "fff7d18c7439c9fdc1c6c4dfec924cb42d3344264ca879780dfaf7ee886e6c1e", upstream: "onnx/"),
        .init(file: "model_quantized.onnx_data", sha256: "002d7483e1c865c35c82220fdb378f185ff213c6d35922b38ae421c8ec72c338", upstream: "onnx/")
    ]

    private static let separatorModel = "convtasnet-da50e0f"
    private static let separator = Weight(
        file: "convtasnet_16k.onnx",
        sha256: "22185d8e13bf5251c0eeab09e52099ac76c063cd9a5e5df1f5c242f535f6f151",
        upstream: separatorModel
    )

    let root = URL.applicationSupportDirectory.appending(path: "Audio2TXT/Models-v1", directoryHint: .isDirectory)

    var hasRecognition: Bool { Self.recognition.allSatisfy { present($0) } }
    var hasSpeakers: Bool { Self.diarization.allSatisfy { present($0) } && present(Self.separator) }

    func asset(_ path: String) -> URL? {
        let components = path.split(separator: "/")
        guard components.count == 3, components[0] == "model" else { return nil }
        let weights = components[1] == "f19f6cc" ? Self.recognition
            : components[1] == Self.diarModel ? Self.diarization
            : components[1] == Self.separatorModel ? [Self.separator] : []
        guard let weight = weights.first(where: { $0.file == components[2] }), present(weight) else { return nil }
        return location(weight)
    }

    private func location(_ weight: Weight) -> URL {
        if weight.upstream == "giga" { return root.appending(path: weight.file) }
        let directory = weight.upstream == Self.separatorModel ? Self.separatorModel : Self.diarModel
        return root.appending(path: directory).appending(path: weight.file)
    }

    private func present(_ weight: Weight) -> Bool {
        let path = location(weight)
        return FileManager.default.fileExists(atPath: path.path) &&
            (try? String(contentsOf: path.appendingPathExtension("sha256"), encoding: .utf8)) == weight.sha256
    }

    func download(includeSpeakers: Bool, updates: AsyncStream<ModelActivity>.Continuation) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        var folder = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let weights = (Self.recognition + (includeSpeakers ? Self.diarization + [Self.separator] : []))
            .filter { !present($0) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 1_800
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        for (index, weight) in weights.enumerated() {
            let fileNumber = "\(index + 1) из \(weights.count)"
            let path = location(weight)
            try manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            let urls: [String]
            if weight.upstream == "giga" {
                urls = [
                    "https://audio2txt.ru/audio/macos-models/v1/\(weight.file)",
                    "https://huggingface.co/Altushkins/GigaAM-v4-onnx/resolve/f19f6cc687410b5e9e5bb5953f8415feda43fc51/gigaam-v4-rnnt/\(weight.file)"
                ]
            } else if weight.upstream == Self.separatorModel {
                urls = [
                    "https://audio2txt.ru/audio/local-assets/model/\(Self.separatorModel)/\(weight.file)",
                    "https://huggingface.co/welcomyou/convtasnet-libri2mix-16k-onnx/resolve/da50e0fa7789356790994bc898290134fef5d42d/\(weight.file)"
                ]
            } else {
                urls = [
                    "https://audio2txt.ru/audio/local-assets/model/\(Self.diarModel)/\(weight.file)",
                    "https://huggingface.co/onnx-community/Nemotron-3-Diarization-ONNX/resolve/353b6f8ad2cac3580e982d7fbdf0a010786b0406/\(weight.upstream)\(weight.file)"
                ]
            }
            for (attempt, source) in urls.enumerated() {
                do {
                    let url = URL(string: source)!
                    let title = attempt == 0 ? "Загрузка моделей · файл \(fileNumber)" : "Повторная загрузка · файл \(fileNumber)"
                    updates.yield(ModelActivity(title: title))
                    let progress = ModelDownloadProgress(title: title, updates: updates)
                    let (file, response) = try await session.download(from: url, delegate: progress)
                    defer { try? manager.removeItem(at: file) }
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw AppError.message("Сервер не отдал файл \(weight.file).")
                    }
                    updates.yield(ModelActivity(title: "Проверка файла \(fileNumber)"))
                    guard try Self.hash(file) == weight.sha256 else {
                        throw AppError.message("Контрольная сумма \(weight.file) не совпала.")
                    }
                    // A marker is written only after an intact model is moved
                    // into place. A failed transfer cannot masquerade as offline readiness.
                    if manager.fileExists(atPath: path.path) { _ = try manager.replaceItemAt(path, withItemAt: file) }
                    else { try manager.moveItem(at: file, to: path) }
                    try weight.sha256.write(to: path.appendingPathExtension("sha256"), atomically: true, encoding: .utf8)
                    break
                } catch {
                    if attempt + 1 == urls.count || Task.isCancelled { throw error }
                }
            }
        }
    }

    private static func hash(_ file: URL) throws -> String {
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        var digest = SHA256()
        while let block = try source.read(upToCount: 1 << 20), !block.isEmpty { digest.update(data: block) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
