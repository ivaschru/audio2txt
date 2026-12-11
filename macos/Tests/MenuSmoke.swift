import AppKit
import SwiftUI

// Compile the actual NSViewRepresentable used by the app. A tiny test window
// exercises SwiftUI updates without loading the local library or requesting TCC.
@main
struct MenuSmoke {
    struct TestView: View {
        let title: String
        let enabled: Bool
        var body: some View {
            NativeActionMenu(title: title, items: Button(title) {})
                .disabled(!enabled)
        }
    }

    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await run()
                print("Native menu smoke passed.")
                exit(0)
            } catch {
                fputs(error.localizedDescription + "\n", stderr)
                exit(1)
            }
        }
        app.run()
    }

    @MainActor
    private static func run() async throws {
        let view = NSHostingView(rootView: TestView(title: "Первый пункт", enabled: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 110),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Audio2TXT menu smoke"
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        let first = try await requestMenu(in: view, title: "Первый пункт", enabled: true)
        view.rootView = TestView(title: "Новый пункт", enabled: false)
        let second = try await requestMenu(in: view, title: "Новый пункт", enabled: false)
        guard first !== second,
              !second.items.contains(where: { $0.title == "Первый пункт" }) else {
            throw Failure("Native menu kept a previous SwiftUI snapshot.")
        }
    }

    @MainActor
    private static func requestMenu(in view: NSView, title: String, enabled: Bool) async throws -> NSMenu {
        // Wait for the representable update, not a fixed rendering delay. The
        // disabled case also verifies state before trying the menu factory.
        for _ in 0..<100 {
            if let button = findButton(in: view), button.isEnabled == enabled,
               button.accessibilityLabel() == title, let menu = button.makeMenu?() {
                menu.update()
                if menu.items.contains(where: { $0.title == title }) { return menu }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure("Timed out waiting for the native menu action: \(title)")
    }

    @MainActor
    private static func findButton(in view: NSView) -> NativeMenuButton? {
        if let button = view as? NativeMenuButton { return button }
        return view.subviews.lazy.compactMap { findButton(in: $0) }.first
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
