import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// A dictation stays bound to its first text field, including while the model
/// is loading. Keep references to accessibility objects, never field contents.
struct DictationTarget {
    private let pid: pid_t
    private let field: AXUIElement

    static func focused() -> Self? {
        guard AXIsProcessTrusted(), let process = NSWorkspace.shared.frontmostApplication,
              let field = currentField(process.processIdentifier) else { return nil }
        return Self(pid: process.processIdentifier, field: field)
    }

    private static func currentField(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let field = unsafeDowncast(value, to: AXUIElement.self)
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &role)
        guard let role = role as? String,
              [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) else { return nil }
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole)
        guard subrole as? String != kAXSecureTextFieldSubrole else { return nil }
        return field
    }

    @MainActor
    func focusedProcess() -> pid_t? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = Self.currentField(pid), CFEqual(current, field) else { return nil }
        return pid
    }
}

@MainActor
final class DictationPaste {
    private struct Request {
        let text: String
        let target: DictationTarget?
        let done: (Bool) -> Void
    }

    private var queue: [Request] = []
    private var savedItems: [NSPasteboardItem] = []
    private var appliedCount: Int?
    private var restoration: Task<Void, Never>?

    func insert(_ text: String, into target: DictationTarget?, done: @escaping (Bool) -> Void) {
        queue.append(Request(text: text, target: target, done: done))
        next()
    }

    private func next() {
        guard restoration == nil, !queue.isEmpty else { return }
        let request = queue.removeFirst()
        guard let pid = request.target?.focusedProcess(), CGPreflightPostEventAccess(),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            reject(request)
            return
        }
        let board = NSPasteboard.general
        savedItems = (board.pasteboardItems ?? []).map { original in
            let copy = NSPasteboardItem()
            for type in original.types {
                if let data = original.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        board.clearContents()
        guard board.setString(request.text, forType: .string) else {
            board.writeObjects(savedItems)
            savedItems = []
            reject(request)
            return
        }
        appliedCount = board.changeCount
        for event in [down, up] {
            event.flags = .maskCommand
            event.postToPid(pid)
        }
        // Keep only one paste in flight. Otherwise a fast next phrase could
        // change the pasteboard before the destination reads the first one.
        restoration = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self else { return }
            self.restore()
            request.done(true)
            self.next()
        }
    }

    private func reject(_ request: Request) {
        let waiting = queue
        queue.removeAll()
        request.done(false)
        for pending in waiting { pending.done(false) }
    }

    func cancel() {
        queue.removeAll()
        restore()
    }

    private func restore() {
        restoration?.cancel()
        restoration = nil
        let board = NSPasteboard.general
        if appliedCount == board.changeCount {
            board.clearContents()
            board.writeObjects(savedItems)
        }
        appliedCount = nil
        savedItems = []
    }
}
