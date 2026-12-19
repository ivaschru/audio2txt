import UIKit

/// В верхней ячейке меняется действие, в нижней находится отдельная ↵.
/// У каждой кнопки свой обработчик. Если распознавание завершится, пока
/// пользователь нажимает крестик, отпускание пальца не сотрёт часть ответа.
@MainActor
final class DictationEditKey {
    private let erase = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    let view: UIStackView
    let enter = UIButton(type: .system)
    static let diameter: CGFloat = 46

    private var repeatTask: Task<Void, Never>?
    // Удаление уже произошло при касании. Даже если повтор прервали
    // сменой поля или выходом за кнопку, отпускание не является новым вводом.
    private var deletedOnTouchDown = false
    private let document: () -> UUID?
    private let deleteBackward: () -> Void

    init(document: @escaping () -> UUID?, deleteBackward: @escaping () -> Void,
         insertReturn: @escaping () -> Void, cancelPhrase: @escaping () -> Void) {
        self.document = document
        self.deleteBackward = deleteBackward
        view = UIStackView(arrangedSubviews: [erase, cancel])
        view.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(white: 0.26, alpha: 1) : .systemGray5
        }
        view.tintColor = .label
        enter.backgroundColor = UIColor(red: 0.035, green: 0.39, blue: 0.85, alpha: 1)
        enter.tintColor = .white
        for key in [view, enter] {
            key.layer.cornerRadius = Self.diameter / 2
        }
        let symbol = UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)
        for key in [erase, cancel, enter] {
            key.setPreferredSymbolConfiguration(symbol, forImageIn: .normal)
        }
        enter.setImage(UIImage(systemName: "return"), for: .normal)
        enter.accessibilityLabel = "Ввод"
        // В отличие от ⌫ здесь нужен завершённый тап. В поле поиска или
        // чате возврат может запустить действие, пока палец ещё на экране.
        enter.addAction(UIAction { [weak self] _ in
            self?.stopDeleting()
            insertReturn()
        }, for: .touchUpInside)
        erase.setImage(UIImage(systemName: "delete.left"), for: .normal)
        erase.accessibilityLabel = "Удалить символ"
        erase.addAction(UIAction { [weak self] _ in self?.startHolding() }, for: .touchDown)
        erase.addAction(UIAction { [weak self] _ in self?.endHolding() }, for: .touchUpInside)
        erase.addAction(UIAction { [weak self] _ in self?.stopDeleting() }, for: .touchDragExit)
        erase.addAction(UIAction { [weak self] _ in
            // После завершения жеста снаружи уже не придёт touchUpInside.
            // Следующая активация VoiceOver должна сработать без touchDown.
            self?.stopDeleting()
            self?.deletedOnTouchDown = false
        }, for: [.touchUpOutside, .touchCancel])
        cancel.setImage(UIImage(systemName: "xmark"), for: .normal)
        cancel.accessibilityLabel = "Отменить фразу"
        cancel.addAction(UIAction { _ in cancelPhrase() }, for: .touchUpInside)
        showCancel(false)
    }

    private func startHolding() {
        stopDeleting()
        deletedOnTouchDown = true
        // Ставим повтор в очередь до вызова прокси. Если редактор сразу
        // сменит поле в ответ на удаление, он уже сможет отменить задачу.
        // Без идентификатора поля безопасно удалить только первый символ.
        if let id = document() { scheduleRepeat(in: id) }
        deleteBackward()
    }

    private func scheduleRepeat(in id: UUID) {
        repeatTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(400))
                var interval = 110
                while !Task.isCancelled {
                    guard self?.repeatOnce(in: id) == true else { return }
                    try await Task.sleep(for: .milliseconds(interval))
                    interval = max(45, interval - 5)
                }
            } catch { /* Подняли палец или скрыли клавишу во время паузы. */ }
        }
    }

    private func repeatOnce(in id: UUID) -> Bool {
        guard id == document() else {
            stopDeleting()
            return false
        }
        deleteBackward()
        return true
    }

    private func endHolding() {
        stopDeleting()
        // VoiceOver может активировать кнопку без события touchDown.
        // Только в этом случае действие ещё не выполнено.
        if !deletedOnTouchDown { deleteBackward() }
        deletedOnTouchDown = false
    }

    func stopDeleting() {
        repeatTask?.cancel()
        repeatTask = nil
    }

    func showCancel(_ active: Bool) {
        if active { stopDeleting() }
        // Пока фраза не готова, нельзя отправить недописанное сообщение.
        // Кнопка вне стека диктовки, поэтому его ширина не меняется.
        enter.isEnabled = !active
        enter.isHidden = active
        let outgoing = active ? erase : cancel
        let incoming = active ? cancel : erase
        // При опросе приложения состояние приходит повторно. Прерываем
        // касание только у уходящей кнопки, чтобы крестик оставался отзывчивым.
        outgoing.isEnabled = false
        outgoing.isHidden = true
        incoming.isHidden = false
        incoming.isEnabled = true
    }
}

/// Обе строки вставляют текст через текущий прокси iOS. Они не читают
/// поле и не зависят от общей папки, сети, разрешения на микрофон или модели.
@MainActor
struct ManualInputKeys {
    let punctuation = UIStackView()
    let spacing = UIStackView()

    init(insert: @escaping (String) -> Void) {
        for row in [punctuation, spacing] {
            row.spacing = 5
            row.distribution = .fillEqually
        }

        func add(_ text: String, _ label: String, image: String? = nil, to row: UIStackView) {
            var style = UIButton.Configuration.filled()
            style.baseBackgroundColor = .secondarySystemGroupedBackground
            style.baseForegroundColor = .label
            style.cornerStyle = .medium
            style.contentInsets = .zero
            if let image {
                style.image = UIImage(systemName: image)
            } else {
                style.title = text == " " ? label : text
            }
            let key = UIButton(configuration: style)
            key.addAction(UIAction { _ in insert(text) }, for: .touchUpInside)
            key.accessibilityLabel = label
            row.addArrangedSubview(key)
        }

        // На узком экране оставляем шесть крупных клавиш в первом ряду.
        // Глобус и удаление находятся во втором, рядом с пробелом и возвратом.
        for (text, label) in [(",", "Запятая"), (".", "Точка"), ("?", "Вопросительный знак"),
                              ("!", "Восклицательный знак"), (":", "Двоеточие"), ("–", "Тире")] {
            add(text, label, to: punctuation)
        }
        add(" ", "Пробел", to: spacing)
        add("\n", "Новая строка", image: "return", to: spacing)
    }
}
