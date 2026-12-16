import CryptoKit
import Foundation

// У async download(from:delegate:) обработчик завершения принадлежит
// Foundation. didWriteData при таком вызове может вообще не приходить.
// Для каждого запроса создаём отдельного делегата и наблюдаем за самой
// задачей. Единственная запись observation происходит в didCreateTask
// на очереди URLSession. Из callback наружу уходит только значение прогресса.
final class ModelDownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let start: ModelActivity
    private let updates: AsyncStream<ModelActivity>.Continuation
    private var observation: NSKeyValueObservation?

    init(start: ModelActivity, updates: AsyncStream<ModelActivity>.Continuation) {
        self.start = start
        self.updates = updates
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        // Размер берём из манифеста, в том числе при ответе без Content-Length.
        // Для повтора начальная позиция та же, что при первой попытке.
        observation = task.observe(\.countOfBytesReceived) { [start, updates] task, _ in
            let bytes = min(start.totalBytes, start.receivedBytes + task.countOfBytesReceived)
            updates.yield(ModelActivity(receivedBytes: bytes, totalBytes: start.totalBytes, detail: start.detail))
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
    // Публикуем только уже проверенный комплект GigaAM одним переименованием.
    // Временный каталог и копирование находятся за пределами главного потока.
    // Повторный запуск не копирует сотни мегабайт и не требует сети.
    func shareRecognition(with channel: DictationChannel) throws {
        let files = FileManager.default
        let destination = channel.weights
        guard !files.fileExists(atPath: destination.path), hasRecognition else { return }
        var temporary = destination.deletingLastPathComponent().appending(path: UUID().uuidString)
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temporary) }
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try temporary.setResourceValues(flags)
        for weight in Self.recognition {
            try files.copyItem(at: location(weight), to: temporary.appending(path: weight.file))
        }
        try files.moveItem(at: temporary, to: destination)
    }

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

    // В комплект входят размеры для всех закреплённых моделей. Ключом служит
    // хеш содержимого, поскольку под одним именем бывают разные версии весов.
    static func modelSizes() throws -> [String: Int64] {
        guard let url = Bundle.main.url(forResource: "model-sizes", withExtension: "json") else {
            throw AppError.message("В приложении нет списка размеров моделей.")
        }
        return try JSONDecoder().decode([String: Int64].self, from: Data(contentsOf: url))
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
        guard !weights.isEmpty else { return }
        let sizes = try Self.modelSizes()
        let plan = try weights.map { weight in
            guard let size = sizes[weight.sha256] else {
                throw AppError.message("Неизвестен размер файла \(weight.file).")
            }
            return (weight, size)
        }
        let total = plan.reduce(Int64(0)) { $0 + $1.1 }
        var done: Int64 = 0
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 1_800
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        for (index, (weight, size)) in plan.enumerated() {
            try Task.checkCancellation()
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
                    try Task.checkCancellation()
                    let url = URL(string: source)!
                    let start = ModelActivity(receivedBytes: done, totalBytes: total,
                        detail: attempt == 0 ? nil : "Повторная загрузка файла \(fileNumber)")
                    updates.yield(start)
                    let progress = ModelDownloadProgress(start: start, updates: updates)
                    let (file, response) = try await session.download(from: url, delegate: progress)
                    defer { try? manager.removeItem(at: file) }
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw AppError.message("Сервер не отдал файл \(weight.file).")
                    }
                    let end = done + size
                    updates.yield(ModelActivity(receivedBytes: end, totalBytes: total,
                                                detail: "Проверка файла \(fileNumber)"))
                    guard try Self.hash(file) == weight.sha256 else {
                        throw AppError.message("Контрольная сумма \(weight.file) не совпала.")
                    }
                    try Task.checkCancellation()
                    // A marker is written only after an intact model is moved
                    // into place. A failed transfer cannot masquerade as offline readiness.
                    if manager.fileExists(atPath: path.path) { _ = try manager.replaceItemAt(path, withItemAt: file) }
                    else { try manager.moveItem(at: file, to: path) }
                    try weight.sha256.write(to: path.appendingPathExtension("sha256"), atomically: true, encoding: .utf8)
                    done = end
                    updates.yield(ModelActivity(receivedBytes: done, totalBytes: total, verified: done == total))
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
        while let block = try source.read(upToCount: 1 << 20), !block.isEmpty {
            try Task.checkCancellation()
            digest.update(data: block)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
