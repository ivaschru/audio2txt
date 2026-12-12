import AppKit

struct DictationBadgePosition: Codable, Equatable {
    static let settingsKey = "dictationBadgePosition"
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
    var dictationDisplayID: String? {
        // A persistent display UUID survives reconnecting an external display.
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

final class DictationBadgePanel: NSPanel {
    var onDragStarted: (() -> Void)?
    var onDragFinished: ((NSScreen?) -> Void)?
    var actionAreaHeight: CGFloat = 0
    private var dragOffset: NSPoint?
    private var forwardingActionClick = false
    private(set) var isDraggingBadge = false

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        // A gesture that starts on the recovery buttons belongs to the hosting
        // view through mouse-up, even if the pointer leaves the button. The
        // rest of the nonactivating panel still moves without stealing focus.
        if event.type == .leftMouseDown {
            forwardingActionClick = event.locationInWindow.y < actionAreaHeight
        }
        if forwardingActionClick,
           [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) {
            if event.type == .leftMouseUp { forwardingActionClick = false }
            super.sendEvent(event)
            return
        }
        let pointer = convertPoint(toScreen: event.locationInWindow)
        // Track the gesture in screen coordinates. SwiftUI can replace the
        // badge's content during the drag, while this window keeps the same
        // pointer offset and leaves the destination text field focused.
        switch event.type {
        case .leftMouseDown:
            dragOffset = NSPoint(x: pointer.x - frame.minX, y: pointer.y - frame.minY)
        case .leftMouseDragged:
            guard let dragOffset else { return }
            if !isDraggingBadge {
                isDraggingBadge = true
                onDragStarted?()
            }
            setFrameOrigin(NSPoint(x: pointer.x - dragOffset.x, y: pointer.y - dragOffset.y))
        case .leftMouseUp:
            dragOffset = nil
            guard isDraggingBadge else { return }
            isDraggingBadge = false
            // Use the display under the pointer for a drop across displays.
            onDragFinished?(NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? screen)
        default:
            super.sendEvent(event)
        }
    }
}
