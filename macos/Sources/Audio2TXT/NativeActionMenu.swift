import AppKit
import SwiftUI

struct NativeActionMenu<Items: View>: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    let items: Items

    func makeNSView(context: Context) -> NativeMenuButton {
        let button = NativeMenuButton(frame: .zero)
        button.isBordered = false
        button.isTransparent = true
        button.target = button
        button.action = #selector(NativeMenuButton.showMenu)
        button.setAccessibilityRole(.menuButton)
        return button
    }

    func updateNSView(_ button: NativeMenuButton, context: Context) {
        button.isEnabled = isEnabled
        button.setAccessibilityLabel(title)
        // Build from the latest items at presentation time. Mutating the root
        // of a hosted menu during a view update can abort on macOS 27.2.1.
        button.makeMenu = { NSHostingMenu(rootView: Group { items }) }
    }
}

final class NativeMenuButton: NSButton {
    var makeMenu: (() -> NSMenu)?

    @objc func showMenu() {
        // A pull-down cell reserves row zero for its title. Open the hosted
        // menu directly so every row remains a command.
        let point = NSPoint(x: bounds.minX, y: isFlipped ? bounds.maxY : bounds.minY)
        makeMenu?().popUp(positioning: nil, at: point, in: self)
    }
}

// A SwiftUI List draws a rectangular selection around a row hosting
// .contextMenu. Present the same commands from the card instead, leaving
// the library's current selection and rounded highlight untouched.
struct NativeRowMenu<Items: View>: NSViewRepresentable {
    let items: Items

    func makeNSView(context: Context) -> RowMenuView {
        RowMenuView()
    }

    func updateNSView(_ view: RowMenuView, context: Context) {
        // List recycles row views. Capture the current recording, including
        // which actions are enabled, and build a fresh menu on demand.
        view.makeMenu = { NSHostingMenu(rootView: Group { items }) }
    }
}

final class RowMenuView: NSView {
    var makeMenu: (() -> NSMenu)?

    static func handles(_ event: NSEvent) -> Bool {
        event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Leave normal clicks, hover, scrolling and swipe gestures to the
        // underlying SwiftUI button and list.
        guard let event = NSApp.currentEvent, Self.handles(event) else { return nil }
        return super.hitTest(point)
    }

    // AppKit asks for the contextual menu directly on Control-click.
    override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() }
}
