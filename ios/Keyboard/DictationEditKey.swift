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
