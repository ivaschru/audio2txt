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
    enum Attempt {
        case waitingForFocus
        case posted(restore: () -> Void)
        case failed
    }

    typealias Schedule = (Duration, @escaping @MainActor () -> Void) -> () -> Void

    private struct Request {
        let text: String
        let target: DictationTarget?
        let done: (Bool) -> Void
    }

    private let attempt: (String, DictationTarget?) -> Attempt
    private let now: () -> ContinuousClock.Instant
    private let schedule: Schedule
    private var queue: [Request] = []
    private var focusDeadline: ContinuousClock.Instant?
    private var focusRetry: (() -> Void)?
    private var pasteInFlight: (() -> Void)?

    init() {
        attempt = Self.post
        now = { .now }
        schedule = { delay, action in
            let task = Task {
                do { try await Task.sleep(for: delay) } catch { return }
                action()
            }
            return { task.cancel() }
        }
    }

    init(attempt: @escaping (String, DictationTarget?) -> Attempt,
         now: @escaping () -> ContinuousClock.Instant, schedule: @escaping Schedule) {
        self.attempt = attempt
        self.now = now
        self.schedule = schedule
    }

    func insert(_ text: String, into target: DictationTarget?, done: @escaping (Bool) -> Void) {
        queue.append(Request(text: text, target: target, done: done))
        next()
    }

    func finish() {
        // While the microphone or model is running, a temporary focus change
        // can recover at any point. At completion keep the copy fallback
        // available promptly if the original field remains unfocused.
        focusDeadline = now().advanced(by: .seconds(1))
    }

    private func next() {
        guard pasteInFlight == nil, focusRetry == nil, let first = queue.first else { return }
        // Requests come from one dictation session and share its original
        // target. Paste the backlog together, retaining the original spaces.
        let text = queue.map(\.text).joined()
        switch attempt(text, first.target) {
        case .waitingForFocus:
            let delay = focusDeadline.map { min(.milliseconds(150), now().duration(to: $0)) }
                ?? .milliseconds(150)
            if delay <= .zero {
                complete(takeQueue(), inserted: false)
                return
            }
            focusRetry = schedule(delay) { [weak self] in
                self?.focusRetry = nil
                self?.next()
            }
        case .posted(let restore):
            // Keep only one paste in flight. Otherwise a fast next phrase
            // could change the pasteboard before the app reads this one.
            let posted = takeQueue()
            let cancel = schedule(.milliseconds(500)) { [weak self] in
                guard let self else { return }
                self.pasteInFlight = nil
                restore()
                self.complete(posted, inserted: true)
                self.next()
            }
            pasteInFlight = { cancel(); restore() }
        case .failed:
            complete(takeQueue(), inserted: false)
        }
    }

    private func takeQueue() -> [Request] {
        let requests = queue
        queue.removeAll()
        return requests
    }

    private func complete(_ requests: [Request], inserted: Bool) {
        for request in requests { request.done(inserted) }
    }

    func cancel() {
        queue.removeAll()
        focusDeadline = nil
        focusRetry?()
        focusRetry = nil
        pasteInFlight?()
        pasteInFlight = nil
    }

    private static func post(_ text: String, to target: DictationTarget?) -> Attempt {
        guard let target, CGPreflightPostEventAccess() else { return .failed }
        guard target.focusedProcess() != nil else { return .waitingForFocus }
        guard
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return .failed
        }
        let board = NSPasteboard.general
        let savedItems = (board.pasteboardItems ?? []).map { original in
            let copy = NSPasteboardItem()
            for type in original.types {
                if let data = original.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            board.writeObjects(savedItems)
            return .failed
        }
        let appliedCount = board.changeCount
        let restore = {
            if appliedCount == board.changeCount {
                board.clearContents()
                board.writeObjects(savedItems)
            }
        }
        // Clipboard providers may take time to supply the snapshot. Confirm
        // that the same field is still active immediately before posting.
        guard let pid = target.focusedProcess() else {
            restore()
            return .waitingForFocus
        }
        for event in [down, up] {
            event.flags = .maskCommand
            event.postToPid(pid)
        }
        return .posted(restore: restore)
    }
}
