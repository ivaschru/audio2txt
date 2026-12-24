import Foundation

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

    let root: URL
    private let editorURL: URL
    init(root: URL? = nil) {
        self.root = root ?? URL.applicationSupportDirectory.appending(path: "Audio2TXT/Models-v1", directoryHint: .isDirectory)
        // Изолированный тестовый каталог не должен обращаться к App Group.
        editorURL = root?.appending(path: "editor-v11.ort") ?? PhraseEditor.modelURL
    }

    var hasEditor: Bool { ModelTransfer.installed(at: editorURL, sha256: PhraseEditor.digest) }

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

    // У разделения два независимых компонента. Например, после обрыва
    // ConvTasNet может ещё скачиваться, а все файлы Nemotron уже проверены.
    // Кнопка догрузки и готовность используют те же отметки, что и загрузчик.
    var missingSpeakerModels: [String] {
        var missing: [String] = []
        if !Self.diarization.allSatisfy({ present($0) }) { missing.append("Nemotron") }
        if !present(Self.separator) { missing.append("ConvTasNet") }
        return missing
    }

    var hasSpeakers: Bool { missingSpeakerModels.isEmpty }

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
        ModelTransfer.installed(at: location(weight), sha256: weight.sha256)
    }

    // В комплект входят размеры для всех закреплённых моделей. Ключом служит
    // хеш содержимого, поскольку под одним именем бывают разные версии весов.
    static func modelSizes() throws -> [String: Int64] {
        guard let url = Bundle.main.url(forResource: "model-sizes", withExtension: "json") else {
            throw AppError.message("В приложении нет списка размеров моделей.")
        }
        return try JSONDecoder().decode([String: Int64].self, from: Data(contentsOf: url))
    }

    // Возвращаем также уже установленные файлы. Для новой загрузки они
    // исключаются, для восстановления входят в исходный объём работы.
    func transfers(includeSpeakers: Bool, includeEditor: Bool = false) throws -> [ModelTransfer] {
        let sizes = try Self.modelSizes()
        let weights = Self.recognition + (includeSpeakers ? Self.diarization + [Self.separator] : [])
        var transfers: [ModelTransfer] = try weights.map { weight in
            guard let size = sizes[weight.sha256] else {
                throw AppError.message("Неизвестен размер файла \(weight.file).")
            }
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
            return ModelTransfer(destination: location(weight), sha256: weight.sha256, size: size,
                                 primary: URL(string: urls[0])!, mirror: URL(string: urls[1])!)
        }
        if includeEditor {
            guard let size = sizes[PhraseEditor.digest] else { throw AppError.message("Неизвестен размер модели оформления.") }
            // Публичный файл релиза поддерживает Range. При отказе отдачи
            // диапазонов тот же источник можно запросить целиком.
            let url = URL(string: "https://github.com/ivaschru/audio2txt/releases/download/dictation-editor-v11/editor-v11.ort")!
            transfers.append(ModelTransfer(destination: editorURL, sha256: PhraseEditor.digest,
                                           size: size, primary: url, mirror: url))
        }
        return transfers
    }
}
