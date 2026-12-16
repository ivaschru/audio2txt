import AVFAudio
import UIKit
import WebKit

/// All speech recognition is local GigaAM. The direct path runs the portable
/// worker in WebKit, so its inference heap never lives in the keyboard process.
/// If capture is unavailable the containing app can handle a single phrase.
final class KeyboardController: UIInputViewController, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate {
    private let status = UILabel()
    private let cancel = UIButton(type: .system)
    private let button = UIButton(type: .system)
    private let center = UIView()
    private var channel: DictationChannel?
    private var page: WKWebView?
    private var panelURL: URL?
    private var server: EngineLocalServer?
    private var field: UUID?
    private var snapshot: TranscriptionDictionary?
    private var pending: DictationChannel.Command?
    private var timer: Timer?
    private var appName: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Audio2TXT" }

    override func viewDidLoad() {
        super.viewDidLoad()
        hasDictationKey = true
        let globe = UIButton(type: .system)
        globe.setImage(UIImage(systemName: "globe"), for: .normal)
        globe.accessibilityLabel = "Следующая клавиатура"
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        cancel.setImage(UIImage(systemName: "xmark"), for: .normal)
        cancel.accessibilityLabel = "Отменить фразу"
        cancel.addAction(UIAction { [weak self] _ in self?.cancelPhrase() }, for: .touchUpInside)
        [globe, cancel].forEach {
            $0.tintColor = .label
            $0.widthAnchor.constraint(equalToConstant: 48).isActive = true
        }
        var style = UIButton.Configuration.filled()
        style.cornerStyle = .capsule
        style.baseBackgroundColor = UIColor(red: 0.64, green: 0.24, blue: 0.11, alpha: 1)
        style.baseForegroundColor = .white
        button.configuration = style
        button.addAction(UIAction { [weak self] _ in self?.toggle() }, for: .touchUpInside)
        mount(button)
        status.font = .systemFont(ofSize: 14, weight: .medium)
        status.textColor = .secondaryLabel
        status.textAlignment = .center
        status.numberOfLines = 2
        status.adjustsFontSizeToFitWidth = true
        let row = UIStackView(arrangedSubviews: [globe, center, cancel])
        let stack = UIStackView(arrangedSubviews: [status, row])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let height = view.heightAnchor.constraint(equalToConstant: 106)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            height, row.heightAnchor.constraint(equalToConstant: 50),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10)
        ])
    }

    private func mount(_ control: UIView) {
        control.translatesAutoresizingMaskIntoConstraints = false
        center.addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: center.leadingAnchor),
            control.trailingAnchor.constraint(equalTo: center.trailingAnchor),
            control.topAnchor.constraint(equalTo: center.topAnchor),
            control.bottomAnchor.constraint(equalTo: center.bottomAnchor)
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        channel = hasFullAccess ? DictationChannel.shared : nil
        begin()
    }

    override func viewWillDisappear(_ animated: Bool) {
        // Preserve only an explicit pending move to the containing app.
        // Audio, the WebKit instance and an in-flight reply must not survive.
        abandon()
        super.viewWillDisappear(animated)
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if let field, field != textDocumentProxy.documentIdentifier { cancelPhrase() }
    }

    private func display(_ message: String, _ title: String, enabled: Bool = true, cancellable: Bool = false) {
        status.text = message
        cancel.isEnabled = cancellable
        cancel.alpha = cancellable ? 1 : 0
        button.isHidden = false
        button.setTitle(title, for: .normal)
        button.isEnabled = enabled
    }

    private func begin() {
        guard let channel else {
            display("Разрешите полный доступ в настройках клавиатуры.", "Диктовать", enabled: false)
            return
        }
        field = textDocumentProxy.documentIdentifier
        if channel.state?.phase == .ready { resumeNative(); return }
        guard FileManager.default.fileExists(atPath: channel.weights.path), channel.dictionary != nil else {
            fallback("Откройте \(appName) для подготовки моделей.")
            return
        }
        // Reuse the app's signed worker, runtime and BPE vocabulary in the
        // parent .app. Only an ephemeral loopback origin serves the panel.
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        display("Audio2TXT · На iPhone", "Подготовка…", enabled: false)
        do {
            let source = try channel.makeServer(app: app)
            server = source
            Task { [weak self] in
                do {
                    let url = try await source.start()
                    guard let self, self.server === source else { return }
                    let config = WKWebViewConfiguration()
                    config.websiteDataStore = .nonPersistent()
                    config.allowsInlineMediaPlayback = true
                    config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "phrase")
                    let web = WKWebView(frame: .zero, configuration: config)
                    self.panelURL = url
                    web.uiDelegate = self
                    web.navigationDelegate = self
                    web.isOpaque = false
                    web.backgroundColor = .clear
                    web.scrollView.isScrollEnabled = false
                    self.page = web
                    self.mount(web)
                    web.load(URLRequest(url: url))
                } catch {
                    if self?.server === source { self?.fallback() }
                }
            }
        } catch { fallback() }
    }

    private func closePanel() {
        guard let source = server else { return }
        server = nil
        panelURL = nil
        source.stop()
        if let web = page {
            page = nil
            web.configuration.userContentController.removeScriptMessageHandler(forName: "phrase", contentWorld: .page)
            web.navigationDelegate = nil
            web.evaluateJavaScript("reset()")
            web.setMicrophoneCaptureState(.none)
            web.removeFromSuperview()
        }
        snapshot = nil
    }

    // WebKit's default .prompt creates a UIAlertController, which aborts
    // the keyboard extension. The OS microphone permission belongs to the
    // app. This second decision only authorizes our own visible local page
    // after a tap. Never show a permission dialog from a keyboard process.
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        guard type == .microphone, frame.isMainFrame, let panelURL, page === webView,
              webView.url == panelURL, webView.window != nil,
              origin.protocol == panelURL.scheme, origin.host == panelURL.host, origin.port == panelURL.port,
              AVAudioApplication.shared.recordPermission == .granted else { return .deny }
        return .grant
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fallback() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fallback() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fallback() }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let page, page === message.webView, message.frameInfo.isMainFrame,
              let body = message.body as? [String: String], field == textDocumentProxy.documentIdentifier else {
            replyHandler(nil, "Панель закрыта")
            return
        }
        if body["type"] == "listening", let dictionary = channel?.dictionary {
            snapshot = dictionary
            cancel.isEnabled = true
            cancel.alpha = 1
            status.text = "Говорите…"
            replyHandler(dictionary.hotwords, nil)
            return
        }
        replyHandler(nil, nil)
        switch body["type"] {
        case "ready": button.isHidden = true
        case "decoding": status.text = "Распознаём на iPhone…"
        case "result":
            cancel.alpha = 0
            cancel.isEnabled = false
            defer { snapshot = nil }
            guard let snapshot, snapshot == channel?.dictionary else {
                status.text = "Словарь изменился. Повторите фразу."
                return
            }
            let cue = Transcript.Cue(start: 0, end: 1, speaker: nil, text: body["text"] ?? "")
            let doc = snapshot.apply(to: Transcript(speakers: [:], cues: [cue]), distinguishSpeakers: false)
            let text = doc.cues.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { textDocumentProxy.insertText(text) }
            status.text = text.isEmpty ? "Речь не распознана" : "Текст вставлен"
        case "unavailable":
            // iOS may refuse the extension's open request. In that case a
            // manual switch picks up the same short-lived gesture once.
            fallback()
            openApp()
        case "denied": fallback("Проверьте доступ к микрофону или диктуйте через приложение.")
        case "interrupted": fallback("Микрофон отключился. Попробуйте ещё раз.")
        default: fallback()
        }
    }

    private func fallback(_ message: String = "Прямая диктовка недоступна на этом iPhone.") {
        closePanel()
        display(message, "Через \(appName)")
    }

    private func openApp() {
        guard let channel, let id = Bundle.main.bundleIdentifier?.dropLast(".Keyboard".count),
              let url = URL(string: "\(id)://dictate") else { return }
        do { try channel.requestStart() }
        catch { fallback("Не удалось связаться с \(appName)."); return }
        display("Откройте \(appName) и вернитесь сюда.", "Ожидаем…", enabled: false, cancellable: true)
        extensionContext?.open(url)
        watchNative()
    }

    private func abandon() {
        timer?.invalidate()
        timer = nil
        closePanel()
        if let pending {
            try? channel?.send(.init(session: pending.session, phrase: pending.phrase, action: .cancel))
        }
        field = nil
        pending = nil
    }

    private func cancelPhrase() {
        channel?.cancelStart()
        abandon()
        begin()
    }

    private func toggle() {
        if let pending {
            send(.init(session: pending.session, phrase: pending.phrase, action: .finish))
        } else { openApp() }
    }

    private func resumeNative() {
        guard let state = channel?.state, state.phase == .ready else { return }
        field = textDocumentProxy.documentIdentifier
        display("Подключаем микрофон…", "Диктовка", enabled: false, cancellable: true)
        send(.init(session: state.session, phrase: UUID(), action: .record))
        watchNative()
    }

    private func watchNative() {
        timer?.invalidate()
        let deadline = Date().addingTimeInterval(15)
        timer = .scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(deadline: deadline) }
        }
    }

    private func send(_ command: DictationChannel.Command) {
        do {
            try channel?.send(command)
            pending = command
        } catch {
            abandon()
            fallback("Не удалось связаться с приложением.")
        }
    }

    private func refresh(deadline: Date) {
        guard let channel else { return }
        guard var cmd = pending else {
            if channel.state?.phase == .ready { resumeNative() }
            else if deadline <= Date() { cancelPhrase() }
            return
        }
        guard let state = channel.state, state.session == cmd.session,
              field == textDocumentProxy.documentIdentifier,
              state.phrase == nil || state.phrase == cmd.phrase else { cancelPhrase(); return }
        if state.phrase == cmd.phrase && (state.phase == .result || state.phase == .failed) {
            if let text = channel.take(session: cmd.session, phrase: cmd.phrase) {
                abandon()
                if state.phase == .result { textDocumentProxy.insertText(text) }
                begin()
                status.text = state.phase == .result ? "Текст вставлен" : text
            }
            return
        }
        if Date().timeIntervalSince(cmd.updated) >= 1 {
            cmd.updated = Date()
            send(cmd)
        }
        if state.phase == .listening && cmd.action == .record {
            display("Говорите…", "Вставить текст", cancellable: true)
        } else if cmd.action == .finish {
            display("Распознаём на iPhone…", "Диктовка", enabled: false, cancellable: true)
        }
    }
}
