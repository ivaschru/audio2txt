import AppKit
import SwiftUI

struct FloatingPanelPosition: Codable, Equatable {
    static let defaultPosition = Self(displayID: nil, trailing: 12, top: 12)

    let displayID: String?
    let trailing: CGFloat
    let top: CGFloat

    init(displayID: String?, trailing: CGFloat, top: CGFloat) {
        self.displayID = displayID
        self.trailing = trailing
        self.top = top
    }

    init(frame: NSRect, visible: NSRect, displayID: String?) {
        self.init(displayID: displayID, trailing: visible.maxX - frame.maxX, top: visible.maxY - frame.maxY)
    }

    func origin(for size: NSSize, in visible: NSRect) -> NSPoint {
        // Relative offsets survive changes to the menu bar, Dock and display
        // arrangement. Clamp when the saved display has become smaller.
        let x = visible.maxX - trailing - size.width
        let y = visible.maxY - top - size.height
        return NSPoint(x: max(visible.minX, min(x, visible.maxX - size.width)),
                       y: min(visible.maxY - size.height, max(y, visible.minY)))
    }
}

extension NSScreen {
    var panelDisplayID: String? {
        // A persistent display UUID survives reconnecting an external display.
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

// Обе панели должны реагировать на первое нажатие, пока пользователь
// работает в другом приложении. Фокус ввода остаётся в этом приложении.
final class PanelHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// Прозрачная подложка сообщает окну фактические границы кнопки после
// раскладки SwiftUI. В отличие от отступов в точках эти границы учитывают
// размер текста, смену состояния и исчезновение «Стоп» при сохранении.
struct PanelActionArea: NSViewRepresentable {
    final class Marker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            (window as? FloatingPanel)?.actionAreas.add(self)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}

final class FloatingPanel: NSPanel {
    enum Kind: String {
        // Ключ и поля JSON у диктовки сохранены для обновления приложения.
        case dictation = "dictationBadgePosition"
        case recording = "recordingPanelPosition"
    }

    private let kind: Kind
    private let defaults: UserDefaults
    private var position: FloatingPanelPosition?
    fileprivate let actionAreas = NSHashTable<NSView>.weakObjects()
    var onDragStarted: (() -> Void)?
    var onDragFinished: (() -> Void)?
    private var dragOffset: NSPoint?
    private(set) var isDraggingPanel = false

    init(_ kind: Kind, defaults: UserDefaults = .standard) {
        self.kind = kind
        self.defaults = defaults
        position = defaults.data(forKey: kind.rawValue)
            .flatMap { try? JSONDecoder().decode(FloatingPanelPosition.self, from: $0) }
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func fit(on defaultScreen: NSScreen?) {
        // При изменении шрифта размер пересчитываем после отпускания мыши,
        // чтобы точка захвата оставалась под указателем до конца жеста.
        guard !isDraggingPanel else { return }
        if let contentView { setContentSize(contentView.fittingSize) }
        // При отключении монитора временно показываем панель в штатном углу.
        // Только явное перетаскивание заменяет сохранённое положение.
        let placement = position ?? .defaultPosition
        let savedScreen = placement.displayID.flatMap { id in
            NSScreen.screens.first { $0.panelDisplayID == id }
        }
        guard let target = savedScreen ?? defaultScreen else { return }
        let disconnected = placement.displayID != nil && savedScreen == nil
        let offsets = disconnected ? FloatingPanelPosition.defaultPosition : placement
        setFrameOrigin(offsets.origin(for: frame.size, in: target.visibleFrame))
    }

    func isAction(at point: NSPoint) -> Bool {
        actionAreas.allObjects.contains { view in
            view.window === self && view.convert(view.bounds, to: nil).contains(point)
        }
    }

    override func sendEvent(_ event: NSEvent) {
        // Решение принимается в момент нажатия. Начатый на кнопке жест
        // целиком обрабатывает SwiftUI, даже если курсор ушёл с кнопки.
        let pointer = convertPoint(toScreen: event.locationInWindow)
        // Координаты экрана остаются стабильными при смещении самого окна.
        switch (event.type, dragOffset) {
        case (.leftMouseDown, _) where !isAction(at: event.locationInWindow):
            dragOffset = NSPoint(x: pointer.x - frame.minX, y: pointer.y - frame.minY)
        case (.leftMouseDragged, let dragOffset?):
            if !isDraggingPanel {
                isDraggingPanel = true
                onDragStarted?()
            }
            setFrameOrigin(NSPoint(x: pointer.x - dragOffset.x, y: pointer.y - dragOffset.y))
        case (.leftMouseUp, .some):
            dragOffset = nil
            guard isDraggingPanel else { return }
            isDraggingPanel = false
            // При переносе через стык дисплеев определяющим будет экран
            // под курсором, даже если большая часть панели ещё на прежнем.
            if let target = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? screen {
                let dropped = FloatingPanelPosition(frame: frame, visible: target.visibleFrame,
                                                    displayID: target.panelDisplayID)
                position = dropped
                defaults.set(try? JSONEncoder().encode(dropped), forKey: kind.rawValue)
                fit(on: target)
            }
            onDragFinished?()
        default:
            super.sendEvent(event)
        }
    }
}
