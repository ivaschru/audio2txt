import UIKit

/// Правая ячейка меняет действие, но всегда занимает одно место в строке.
/// У каждой кнопки свой обработчик. Если распознавание завершится, пока
/// пользователь нажимает крестик, отпускание пальца не сотрёт часть ответа.
@MainActor
final class DictationEditKey {
    private let erase = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    let view: UIStackView

    init(deleteBackward: @escaping () -> Void, cancelPhrase: @escaping () -> Void) {
        view = UIStackView(arrangedSubviews: [erase, cancel])
        view.tintColor = .label
        erase.setImage(UIImage(systemName: "delete.left"), for: .normal)
        erase.accessibilityLabel = "Удалить символ"
        erase.addAction(UIAction { _ in deleteBackward() }, for: .touchUpInside)
        cancel.setImage(UIImage(systemName: "xmark"), for: .normal)
        cancel.accessibilityLabel = "Отменить фразу"
        cancel.addAction(UIAction { _ in cancelPhrase() }, for: .touchUpInside)
        showCancel(false)
    }

    func showCancel(_ active: Bool) {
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
