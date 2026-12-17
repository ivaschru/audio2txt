import UIKit

/// Правая ячейка меняет действие, но всегда занимает одно место в строке.
/// У каждой кнопки свой обработчик. Если распознавание завершится, пока
/// пользователь нажимает крестик, отпускание пальца не сотрёт часть ответа.
@MainActor
final class DictationEditKey {
    private let erase = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    let view: UIStackView

    private var repeatTask: Task<Void, Never>?
    private var heldDocument: UUID?
    private var suppressTap = false
    private let document: () -> UUID?
    private let deleteBackward: () -> Void

    init(document: @escaping () -> UUID?, deleteBackward: @escaping () -> Void, cancelPhrase: @escaping () -> Void) {
        self.document = document
        self.deleteBackward = deleteBackward
        view = UIStackView(arrangedSubviews: [erase, cancel])
        view.tintColor = .label
        erase.setImage(UIImage(systemName: "delete.left"), for: .normal)
        erase.accessibilityLabel = "Удалить символ"
        erase.addAction(UIAction { [weak self] _ in self?.startHolding() }, for: .touchDown)
        erase.addAction(UIAction { [weak self] _ in self?.endHolding() }, for: .touchUpInside)
        erase.addAction(UIAction { [weak self] _ in self?.stopDeleting() }, for: .touchDragExit)
        erase.addAction(UIAction { [weak self] _ in
            // После завершения жеста снаружи уже не придёт touchUpInside.
            // Следующая активация VoiceOver должна сработать без touchDown.
            self?.stopDeleting()
            self?.suppressTap = false
        }, for: [.touchUpOutside, .touchCancel])
        cancel.setImage(UIImage(systemName: "xmark"), for: .normal)
        cancel.accessibilityLabel = "Отменить фразу"
        cancel.addAction(UIAction { _ in cancelPhrase() }, for: .touchUpInside)
        showCancel(false)
    }

    private func startHolding() {
        stopDeleting()
        suppressTap = false
        // Без устойчивого идентификатора оставляем одиночное нажатие.
        // Повтор не должен перейти в поле, которое открылось за время паузы.
        guard let id = document() else { return }
        heldDocument = id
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
        suppressTap = true
        deleteBackward()
        return true
    }

    private func endHolding() {
        // После серии удалений отпускание не добавляет ещё одно. Обычный
        // touchUpInside без touchDown (активация VoiceOver) остаётся кликом.
        let tap = !suppressTap && (heldDocument == nil || heldDocument == document())
        stopDeleting()
        suppressTap = false
        if tap { deleteBackward() }
    }

    func stopDeleting() {
        if repeatTask != nil { suppressTap = true }
        repeatTask?.cancel()
        repeatTask = nil
        heldDocument = nil
    }

    func showCancel(_ active: Bool) {
        if active { stopDeleting() }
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
