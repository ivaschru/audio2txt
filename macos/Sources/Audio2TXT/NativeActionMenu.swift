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
