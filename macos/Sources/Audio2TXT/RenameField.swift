import AppKit
import SwiftUI

struct RecordingTitle: View {
    let title: String
    let renaming: Bool

    var body: some View {
        let label = Text(title).audioFont(.title, weight: .semibold).lineLimit(2)
            .padding(.vertical, 4)
        // Если скрыть выделенный заголовок только через opacity(0),
        // AppKit может не нарисовать его после Escape.
        // Пока открыт редактор, для расчёта высоты строки достаточно
        // обычного текста. При выходе создаём выделяемый заголовок заново.
        if renaming {
            label
        } else {
            label.textSelection(.enabled).accessibilityAddTraits(.isHeader)
        }
    }
}

// У системного поля ввода область выделения расширяется при горизонтальной
// прокрутке. В узком окне это сдвигало начало длинного названия на рамку.
// Однострочный редактор в собственной области прокрутки сохраняет начало
// строки у левого края и показывает курсор, когда пользователь идёт в конец.
struct RenameField: NSViewRepresentable {
    @Environment(\.audioTextScale) private var scale
    @Binding var title: String
    let save: () -> Void
    let cancel: () -> Void

    private var font: NSFont {
        .systemFont(ofSize: scale.size(CGFloat(AudioTextRole.title.rawValue)), weight: .semibold)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        let editor = context.coordinator.editor
        editor.drawsBackground = false
        editor.isRichText = false
        editor.isFieldEditor = true
        editor.allowsUndo = true
        // Поле растёт по ширине текста. Положение курсора и прокрутку
        // при вводе, выделении и переходе в конец ведёт AppKit.
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isHorizontallyResizable = true
        editor.isVerticallyResizable = false
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = editor.maxSize
        editor.textContainer?.lineFragmentPadding = 0
        editor.setAccessibilityLabel("Название записи")
        editor.delegate = context.coordinator
        editor.string = title
        scroll.documentView = editor
        editor.selectAll(nil)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.input = self
        // Не назначаем строку заново на обновлениях таймера плеера,
        // иначе сбрасываются выделение и незаконченный ввод с клавиатуры.
        let editor = context.coordinator.editor
        if editor.font != font {
            editor.font = font
            editor.setFrameSize(NSSize(width: editor.frame.width, height: context.coordinator.lineHeight))
            editor.sizeToFit()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        // Высоту задаёт полная строка тем же шрифтом, что у заголовка.
        // Рамку и отступы SwiftUI рисует снаружи.
        CGSize(width: proposal.width ?? 0, height: context.coordinator.lineHeight)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let editor = NSTextView()
        var lineHeight: CGFloat { editor.layoutManager!.defaultLineHeight(for: input.font) }
        var input: RenameField

        init(_ input: RenameField) { self.input = input }

        func textDidChange(_ notification: Notification) {
            input.title = editor.string
        }

        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)): input.save()
            case #selector(NSResponder.cancelOperation(_:)): input.cancel()
            default: return false
            }
            return true
        }
    }
}
