import UIKit

/// iOS даёт микрофон основному приложению. Клавиатура передаёт ему только
/// команды и вставляет ответ через системный прокси, без буфера обмена.
final class KeyboardController: UIInputViewController {
    private let speak = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    private let status = UILabel()
    private var channel: DictationChannel?
    private var pending: DictationChannel.Command?
    private var field: UUID?
    private var timer: Timer?
    private var feedback: String?
    private let accent = UIColor(red: 0.68, green: 0.22, blue: 0.09, alpha: 1)

    override func viewDidLoad() {
        super.viewDidLoad()
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let height = view.heightAnchor.constraint(equalToConstant: 267)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            height, stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 5),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -5)
        ])
        status.font = .systemFont(ofSize: 13, weight: .medium)
        status.textColor = .secondaryLabel
        status.textAlignment = .center
        status.numberOfLines = 2
        status.adjustsFontSizeToFitWidth = true
        status.minimumScaleFactor = 0.8
        stack.addArrangedSubview(status)
        status.heightAnchor.constraint(equalToConstant: 32).isActive = true
        speak.addAction(UIAction { [weak self] _ in self?.toggle() }, for: .touchUpInside)
        cancel.setImage(UIImage(systemName: "xmark"), for: .normal)
        cancel.tintColor = .label
        cancel.addAction(UIAction { [weak self] _ in self?.dismissPhrase() }, for: .touchUpInside)
        cancel.widthAnchor.constraint(equalToConstant: 46).isActive = true
        let actions = UIStackView(arrangedSubviews: [speak, cancel])
        actions.heightAnchor.constraint(equalToConstant: 46).isActive = true
        stack.addArrangedSubview(actions)

        // Базовый ввод и смена клавиатуры доступны без полного доступа.
        let rows = UIStackView()
        rows.axis = .vertical
        rows.spacing = 5
        rows.distribution = .fillEqually
        stack.addArrangedSubview(rows)
        for letters in ["йцукенгшщзхъ", "фывапролджэ", "ячсмитьбюё"] {
            let row = UIStackView()
            row.distribution = .fillEqually
            row.spacing = 4
            for char in letters {
                row.addArrangedSubview(key(String(char)) { $0.textDocumentProxy.insertText(String(char)) })
            }
            rows.addArrangedSubview(row)
        }
        let globe = key("") { _ in }
        globe.setImage(UIImage(systemName: "globe"), for: .normal)
        globe.accessibilityLabel = "Следующая клавиатура"
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        let space = key("Пробел") { $0.textDocumentProxy.insertText(" ") }
        let erase = key("⌫") { $0.textDocumentProxy.deleteBackward() }
        erase.accessibilityLabel = "Удалить символ"
        let enter = key("↵") { $0.textDocumentProxy.insertText("\n") }
        enter.accessibilityLabel = "Новая строка"
        let bottom = UIStackView(arrangedSubviews: [
            globe, key(",") { $0.textDocumentProxy.insertText(",") }, space,
            key(".") { $0.textDocumentProxy.insertText(".") }, erase, enter
        ])
        bottom.spacing = 5
        for button in bottom.arrangedSubviews where button !== space {
            button.widthAnchor.constraint(equalTo: bottom.widthAnchor, multiplier: 0.12).isActive = true
        }
        rows.addArrangedSubview(bottom)
    }

    private func key(_ text: String, action: @escaping (KeyboardController) -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.backgroundColor = .secondarySystemGroupedBackground
        button.layer.cornerRadius = 6
        button.tintColor = .label
        button.titleLabel?.font = .systemFont(ofSize: 18)
        button.setTitle(text, for: .normal)
        button.addAction(UIAction { [weak self] _ in if let self { action(self) } }, for: .touchUpInside)
        return button
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        channel = hasFullAccess ? DictationChannel.shared : nil
        refresh()
        timer?.invalidate()
        timer = .scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        timer?.invalidate()
        timer = nil
        abandon()
        super.viewWillDisappear(animated)
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if let field, field != textDocumentProxy.documentIdentifier { abandon() }
    }

    private func abandon() {
        if let pending {
            try? channel?.send(.init(session: pending.session, phrase: pending.phrase, action: .cancel))
        }
        field = nil
        pending = nil
    }

    private func dismissPhrase() {
        if pending != nil { abandon() }
        else if let channel, let state = channel.state {
            try? channel.send(.init(session: state.session, phrase: UUID(), action: .close))
        }
        feedback = nil
        refresh()
    }

    private func toggle() {
        guard let channel, let state = channel.state else { return }
        feedback = nil
        if let pending, pending.phrase == state.phrase, state.phase == .listening {
            send(.init(session: state.session, phrase: pending.phrase, action: .finish))
        } else if state.phase == .ready && pending == nil {
            field = textDocumentProxy.documentIdentifier
            send(.init(session: state.session, phrase: UUID(), action: .record))
        }
        refresh()
    }

    private func send(_ command: DictationChannel.Command) {
        do {
            try channel?.send(command)
            pending = command
        } catch {
            abandon()
            feedback = "Не удалось связаться с приложением."
        }
    }

    private func refresh() {
        guard let channel, let state = channel.state else {
            abandon()
            feedback = nil
            display(hasFullAccess ? "В Audio2TXT нажмите клавишу с иконкой клавиатуры и включите диктовку."
                                  : "Разрешите полный доступ для диктовки в настройках клавиатуры.",
                    "Диктовка выключена", "mic.slash", enabled: false, close: false)
            return
        }
        if var cmd = pending {
            // documentIdentifier отличает поле от соседнего даже при
            // одинаковом тексте. Текст поля клавиатура не запрашивает.
            guard cmd.session == state.session, field == textDocumentProxy.documentIdentifier,
                  state.phrase == nil || state.phrase == cmd.phrase else { abandon(); return }
            if state.phrase == cmd.phrase && (state.phase == .result || state.phase == .failed) {
                if let text = channel.take(session: cmd.session, phrase: cmd.phrase) {
                    abandon()
                    if state.phase == .result {
                        textDocumentProxy.insertText(text)
                        feedback = "Текст вставлен"
                    } else { feedback = text }
                }
            } else if Date().timeIntervalSince(cmd.updated) >= 1 {
                cmd.updated = Date()
                send(cmd)
            }
        }
        if let pending, state.phase == .listening && pending.action == .record {
            display("Говорите…", "Вставить текст", "checkmark", enabled: true)
        } else if pending != nil {
            display(pending?.action == .finish ? "Распознаём на iPhone…" : "Подключаем микрофон…",
                    "Диктовка", "waveform", enabled: false)
        } else {
            display(feedback ?? "Audio2TXT · На iPhone", "Диктовать", "mic.fill", enabled: state.phase == .ready)
        }
    }

    private func display(_ message: String, _ title: String, _ symbol: String, enabled: Bool, close: Bool = true) {
        cancel.isHidden = !close
        cancel.accessibilityLabel = pending == nil ? "Выключить диктовку" : "Отменить фразу"
        guard message != status.text || speak.isEnabled != enabled else { return }
        status.text = message
        var style = UIButton.Configuration.filled()
        style.title = title
        style.image = UIImage(systemName: symbol)
        style.imagePadding = 9
        style.cornerStyle = .capsule
        style.baseBackgroundColor = accent
        style.baseForegroundColor = .white
        speak.configuration = style
        speak.isEnabled = enabled
    }
}
