import AVFAudio
import UIKit
import WebKit

/// All speech recognition is local GigaAM. The direct path runs the portable
/// worker in WebKit, so its inference heap never lives in the keyboard process.
/// Диктовку через приложение пользователь может начать только там сам.
final class KeyboardController: UIInputViewController, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate {
    private let idleStatus = "Audio2TXT · Локально"
    private let status = UILabel()
    private let globe = UIButton(type: .system)
    // Удаление выполняет редактор текущего приложения. Клавиатура не читает
    // текст, не копирует его в WebKit и не хранит предыдущую фразу.
    private lazy var editKey = DictationEditKey(
        document: { [weak self] in self?.currentField },
        deleteBackward: { [weak self] in self?.textDocumentProxy.deleteBackward() },
        // Как и у ручной раскладки, действие Ввода определяет само поле.
        // Не читаем текст и не имитируем нажатие кнопки поиска в приложении.
        insertReturn: { [weak self] in self?.textDocumentProxy.insertText("\n") },
        cancelPhrase: { [weak self] in self?.cancelPhrase() }
    )
    private lazy var manual = ManualInputKeys { [weak self] text in
        self?.textDocumentProxy.insertText(text)
    }
    private let button = UIButton(type: .system)
    private let center = UIView()
    private let buttonHeight = DictationEditKey.actionHeight
    private var editPosition: NSLayoutConstraint?
    private var channel: DictationChannel?
    private var page: WKWebView?
    private var panelURL: URL?
    private var server: EngineLocalServer?
    private var field: UUID?
    private var snapshot: TranscriptionDictionary?
    private var formatting: Task<Void, Never>?
    private var pending: DictationChannel.Command?
    private var timer: Timer?
    private var appName: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Audio2TXT" }

    // При уходе из поля iOS ещё может вызвать textDidChange, хотя прокси
    // уже вернул nil вместо заявленного в SDK NSUUID. Прямое чтение
    // documentIdentifier в Swift падает до любой проверки. Вызываем тот
    // же публичный getter как Objective-C и разрешаем отсутствие поля.
    private var currentField: UUID? {
        let getter = #selector(getter: UITextDocumentProxy.documentIdentifier)
        return textDocumentProxy.perform(getter)?.takeUnretainedValue() as? UUID
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        globe.setImage(UIImage(systemName: "globe"), for: .normal)
        globe.accessibilityLabel = "Следующая клавиатура"
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        globe.tintColor = .label
        // Слой WebKit может рисовать за скруглённым фоном HTML-кнопки.
        // Ограничиваем всю поверхность тем же контуром, что и у UIKit.
        center.clipsToBounds = true
        center.layer.cornerRadius = buttonHeight / 2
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
        let row = UIStackView(arrangedSubviews: [globe, center, manual.spacing])
        row.spacing = 12
        row.alignment = .fill
        let diameter = DictationEditKey.diameter
        let globeWidth = globe.widthAnchor.constraint(equalToConstant: diameter)
        // При наличии системного глобуса стек сам освобождает его место.
        globeWidth.priority = .defaultHigh
        let height = view.heightAnchor.constraint(equalToConstant: 114)
        height.priority = .defaultHigh
        let enter = editKey.enter
        let cancel = editKey.cancel
        let erase = editKey.erase
        for item in [status, manual.punctuation, row, erase, enter, cancel] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }

        // Верхний текст центрируется по всей панели. Симметричные поля
        // оставляют место для ⌫ даже у длинного двухстрочного сообщения.
        NSLayoutConstraint.activate([
            height, globeWidth,
            status.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14 + diameter + 12),
            status.topAnchor.constraint(equalTo: view.topAnchor, constant: 7),
            status.heightAnchor.constraint(equalToConstant: diameter),
            manual.punctuation.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
            manual.punctuation.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -6),
            manual.punctuation.topAnchor.constraint(equalTo: status.topAnchor),
            manual.punctuation.heightAnchor.constraint(equalTo: status.heightAnchor),

            row.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: enter.leadingAnchor, constant: -12),
            row.heightAnchor.constraint(equalToConstant: buttonHeight),
            row.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6),
            enter.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            enter.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -15),
            enter.widthAnchor.constraint(equalToConstant: diameter),
            enter.heightAnchor.constraint(equalToConstant: diameter),
            erase.centerXAnchor.constraint(equalTo: enter.centerXAnchor),
            erase.widthAnchor.constraint(equalTo: enter.widthAnchor),
            erase.heightAnchor.constraint(equalTo: enter.heightAnchor),
            // Центр отмены совпадает с ↵, диаметр — с высотой основной
            // кнопки. Скрытая ↵ сохраняет правый отступ в обоих режимах.
            cancel.centerXAnchor.constraint(equalTo: enter.centerXAnchor),
            cancel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            cancel.widthAnchor.constraint(equalTo: row.heightAnchor),
            cancel.heightAnchor.constraint(equalTo: row.heightAnchor)
        ])
        showManualInput(false)
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // На iPhone с системным глобусом второй переключатель не нужен.
        // iOS пересчитывает это условие при изменении раскладки.
        globe.isHidden = !needsInputModeSwitchKey
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Сообщаем о собственной кнопке диктовки при подключении к
        // очередному полю. В viewDidLoad системная панель ещё не подключена.
        hasDictationKey = true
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
        // После возврата из настроек iOS может использовать тот же контроллер.
        // Без полного доступа даже не создаём канал связи и локальный сервер.
        channel = hasFullAccess ? DictationChannel.shared : nil
        showManualInput(channel == nil)
        if channel != nil { begin() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        // Скрытие панели отзывает и запись, и право вставить поздний ответ.
        editKey.stopDeleting()
        abandon()
        channel = nil
        super.viewWillDisappear(animated)
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        guard channel != nil, field != currentField else { return }
        editKey.stopDeleting()
        cancelPhrase()
    }

    private func showManualInput(_ manualMode: Bool) {
        manual.punctuation.isHidden = !manualMode
        manual.spacing.isHidden = !manualMode
        center.isHidden = manualMode
        status.isHidden = manualMode
        // В ручном режиме верхний ряд полностью занят пунктуацией, а ↵
        // уже есть рядом с пробелом. Переносим туда только ⌫.
        editKey.showCancel(false)
        editKey.enter.isHidden = manualMode
        editPosition?.isActive = false
        let row = manualMode ? editKey.enter.centerYAnchor : status.centerYAnchor
        editPosition = editKey.erase.centerYAnchor.constraint(equalTo: row)
        editPosition?.isActive = true
    }

    private func display(_ message: String, _ title: String, enabled: Bool = true, cancellable: Bool = false) {
        status.text = message
        editKey.showCancel(cancellable)
        button.isHidden = false
        button.setTitle(title, for: .normal)
        button.isEnabled = enabled
    }

    private func begin() {
        guard let channel else { return }
        guard let id = currentField else {
            // Не привязываем микрофон к исчезнувшему полю. Следующее
            // textDidChange с доступным документом снова подготовит панель.
            display("Выберите поле для ввода", "Диктовать", enabled: false)
            return
        }
        field = id
        if channel.state?.phase == .ready { resumeNative(); return }
        guard FileManager.default.fileExists(atPath: channel.weights.path), channel.dictionary != nil else {
            fallback("Подготовьте модели в настройках \(appName).")
            return
        }
        // Reuse the app's signed worker, runtime and BPE vocabulary in the
        // parent .app. Only an ephemeral loopback origin serves the panel.
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        display(idleStatus, "Подготовка…", enabled: false)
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
                    web.scrollView.contentInsetAdjustmentBehavior = .never
                    if #available(iOS 26.0, *) {
                        // Панель занимает одну строку, за ней нет текста,
                        // который нужно размывать при прокрутке.
                        web.scrollView.topEdgeEffect.isHidden = true
                        web.scrollView.bottomEdgeEffect.isHidden = true
                    }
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
        formatting?.cancel()
        formatting = nil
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
              let body = message.body as? [String: String], let field, field == currentField else {
            replyHandler(nil, "Панель закрыта")
            return
        }
        if body["type"] == "listening", let dictionary = channel?.dictionary {
            snapshot = dictionary
            editKey.showCancel(true)
            status.text = "Говорите…"
            replyHandler(["hotwords": dictionary.hotwords, "hints": dictionary.hints], nil)
            return
        }
        // Только автономная панель возвращает сырой результат. Вторая ветка
        // принимает готовый текст из приложения через DictationChannel.
        if body["type"] == "result" {
            guard let dictionary = snapshot, dictionary == channel?.dictionary else {
                editKey.showCancel(false)
                status.text = "Словарь изменился. Повторите фразу."
                replyHandler(nil, nil)
                return
            }
            let cue = Transcript.Cue(start: 0, end: 1, speaker: nil, text: body["text"] ?? "")
            let doc = dictionary.apply(to: Transcript(speakers: [:], cues: [cue]), distinguishSpeakers: false)
            let raw = doc.cues.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let smart = PhraseEditor.enabled
            if smart { status.text = "Оформляем текст…" }
            formatting = Task { @MainActor [weak self, weak page] in
                defer { replyHandler(nil, nil) }
                let text = await PhraseEditor.apply(raw, enabled: smart)
                guard !Task.isCancelled, let self, let page, self.page === page,
                      self.field == field, self.currentField == field else { return }
                self.formatting = nil
                self.snapshot = nil
                self.editKey.showCancel(false)
                guard dictionary == self.channel?.dictionary else {
                    self.status.text = "Словарь изменился. Повторите фразу."
                    return
                }
                if !text.isEmpty { self.textDocumentProxy.insertText(text) }
                self.status.text = text.isEmpty ? "Речь не распознана" : "Текст вставлен"
            }
            return
        }
        replyHandler(nil, nil)
        switch body["type"] {
        case "ready": button.isHidden = true
        case "starting": editKey.showCancel(true)
        case "idle":
            snapshot = nil
            editKey.showCancel(false)
            status.text = idleStatus
        case "decoding": status.text = "Распознаём на iPhone…"
        case "denied":
            retryInPanel(AVAudioApplication.shared.recordPermission == .granted
                ? "Микрофон недоступен. Попробуйте ещё раз."
                : "Разрешите доступ к микрофону для \(appName) в настройках iPhone.")
        case "interrupted", "unavailable":
            retryInPanel("Микрофон недоступен. Попробуйте ещё раз.")
        case "failed": retryInPanel("Не удалось распознать речь. Повторите фразу.")
        default: break
        }
    }

    // После сбоя записи panel.js уже остановил микрофон и сбросил worker.
    // Сохраняем страницу, чтобы следующий тап сразу начал новую попытку
    // из того же поля. Программный клик лишил бы WebKit жеста пользователя.
    private func retryInPanel(_ message: String) {
        snapshot = nil
        editKey.showCancel(false)
        status.text = message
    }

    // При ошибке загрузки самой страницы её кнопка недоступна. Показываем
    // кнопку UIKit, которая заново подготовит панель без включения микрофона.
    private func fallback(_ message: String = "Не удалось загрузить панель диктовки.") {
        closePanel()
        display(message, "Повторить")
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
        abandon()
        begin()
    }

    private func toggle() {
        if let pending {
            send(.init(session: pending.session, phrase: pending.phrase, action: .finish))
        } else { begin() }
    }

    private func resumeNative() {
        guard let state = channel?.state, state.phase == .ready else { return }
        guard let field, field == currentField else { return }
        display("Подключаем микрофон…", "Диктовка", enabled: false, cancellable: true)
        // Только явно запущенная в приложении фраза имеет сессию ready.
        send(.init(session: state.session, phrase: UUID(), action: .record))
        if pending != nil { watchNative() }
    }

    private func watchNative() {
        timer?.invalidate()
        timer = .scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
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

    private func refresh() {
        guard let channel, var cmd = pending else { return }
        guard let state = channel.state, state.session == cmd.session,
              let field, field == currentField,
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
            guard pending != nil else { return }
        }
        if state.phase == .listening && cmd.action == .record {
            display("Говорите…", "Вставить текст", cancellable: true)
        } else if cmd.action == .finish {
            display("Распознаём на iPhone…", "Диктовка", enabled: false, cancellable: true)
        }
    }
}
