import UIKit
import UniformTypeIdentifiers

/// The host is not launched by the extension. Publish only completed copies
/// into the app-group inbox and let the next foreground visit import them.
final class ShareController: UIViewController {
    private let titleLabel = UILabel()
    private let actionButton = UIButton(type: .system)
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        titleLabel.text = "Добавить в Audio2TXT"
        titleLabel.font = .preferredFont(forTextStyle: .title2)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        actionButton.setTitle("Готово", for: .normal)
        actionButton.isHidden = true
        actionButton.addTarget(self, action: #selector(done), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [titleLabel, actionButton])
        stack.axis = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 28),
            actionButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { await receive() }
    }

    private func receive() async {
        guard let context = extensionContext else { return }
        let providers = context.inputItems.compactMap { ($0 as? NSExtensionItem)?.attachments }.flatMap { $0 }
        let audio = providers.compactMap { provider in
            provider.registeredTypeIdentifiers.first {
                guard let type = UTType($0) else { return false }
                return type.conforms(to: .audio) || type.conforms(to: .movie)
            }.map { (provider, $0) }
        }
        guard !audio.isEmpty, let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.ru.audio2txt.ios") else {
            show("Audio2TXT принимает аудио и видео.")
            return
        }
        let inbox = root.appending(path: "Incoming", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            for (provider, type) in audio {
                try await copy(provider, type: type, to: inbox)
            }
            show("Готово. Запись появится в Audio2TXT при открытии приложения.")
        } catch { show("Не удалось добавить все записи. \(error.localizedDescription)") }
    }

    private func copy(_ provider: NSItemProvider, type: String, to inbox: URL) async throws {
        // Считываем имя на главном потоке. Обработчик файла вызывается
        // на очереди источника, куда NSItemProvider передавать нельзя.
        let suggestedName = provider.suggestedName
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? NSError(domain: "Audio2TXT.Share", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Источник не отдал файл."]))
                    return
                }
                let fm = FileManager.default
                let identifier = UUID().uuidString
                let staging = inbox.appending(path: "." + identifier)
                let finished = inbox.appending(path: identifier)
                do {
                    try fm.createDirectory(at: staging, withIntermediateDirectories: false)
                    let ext = url.pathExtension.isEmpty ? (UTType(type)?.preferredFilenameExtension ?? "m4a") : url.pathExtension
                    let suggested = suggestedName.map { ($0 as NSString).deletingPathExtension } ?? url.deletingPathExtension().lastPathComponent
                    let clean = suggested.components(separatedBy: CharacterSet(charactersIn: "/:").union(.newlines)).joined(separator: " ")
                    let name = clean.isEmpty ? "Запись" : String(clean.prefix(150))
                    try fm.copyItem(at: url, to: staging.appending(path: name).appendingPathExtension(ext))
                    try fm.moveItem(at: staging, to: finished)
                    continuation.resume()
                } catch {
                    try? fm.removeItem(at: staging)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func show(_ message: String) {
        titleLabel.text = message
        actionButton.isHidden = false
    }

    @objc private func done() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}
