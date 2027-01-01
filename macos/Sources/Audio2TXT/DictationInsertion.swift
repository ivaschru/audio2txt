import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Resolve the destination from the current desktop state each time. Query
/// accessibility traits only. Reading the contents of the field isn't needed.
@MainActor
private enum DictationFocus {
    static func activeEditor() -> (pid: pid_t, field: AXUIElement)? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let field = focusedElement(pid), acceptsText(field) else { return nil }
        // The user can switch apps while the accessibility requests run.
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid ? (pid, field) : nil
    }

    /// У Electron чтение буфера и применение текста к документу происходят
    /// в разных процессах. Следим только за позицией курсора и длиной
    /// выделения в исходном поле. Сам текст редактора не запрашиваем.
    static func selection(in field: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    /// Chromium may expose only the application until an assistive client
    /// asks for its UI tree. This includes Electron apps with renamed
    /// frameworks. Check their packaged resources, not the app name.
    static func prepareEditor(_ pid: pid_t) -> Bool {
        guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL,
              usesChromium(bundle), AXIsProcessTrusted(), focusedElement(pid) == nil else { return false }
        let app = AXUIElementCreateApplication(pid)
        let enhanced = "AXEnhancedUserInterface" as CFString
        var enabled: CFTypeRef?
        AXUIElementCopyAttributeValue(app, enhanced, &enabled)
        guard enabled as? Bool != true else { return false }

        // Electron documents AXManualAccessibility. Some hosts reject it
        // but handle Chromium's alternative before returning notImplemented.
        // Neither result proves that a field is editable. Only a fresh
        // focusedElement lookup can let the queued paste through.
        let result = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if result == .attributeUnsupported || result == .notImplemented {
            let fallback = AXUIElementSetAttributeValue(app, enhanced, kCFBooleanTrue)
            return fallback == .success || fallback == .notImplemented
        }
        return result == .success
    }

    static func usesChromium(_ bundle: URL) -> Bool {
        let contents = bundle.appendingPathComponent("Contents")
        let files = FileManager.default
        if files.fileExists(atPath: contents.appendingPathComponent("Resources/app.asar").path) { return true }
        let frameworks = contents.appendingPathComponent("Frameworks")
        let children = (try? files.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil)) ?? []
        return children.contains { framework in
            framework.pathExtension == "framework" &&
                files.fileExists(atPath: framework.appendingPathComponent("Resources/chrome_100_percent.pak").path)
        }
    }

    private static func focusedElement(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func acceptsText(_ field: AXUIElement) -> Bool {
        func attribute(_ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(field, name as CFString, &value)
            return value
        }
        // Private password controls must not receive text automatically.
        guard attribute(kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              attribute(kAXEnabledAttribute) as? Bool != false else { return false }
        if let editable = attribute(kAXIsEditableAttribute) as? Bool { return editable }
        if let role = attribute(kAXRoleAttribute) as? String,
           [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) {
            return true
        }
        // Some custom editors use a different AX role and advertise an
        // ability to replace their selected text instead.
        var replaceable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &replaceable) == .success
            && replaceable.boolValue
    }
}

@MainActor
final class DictationPaste {
    enum Progress {
        case ready       // Буфер можно освободить.
        case unchanged   // Редактор по-прежнему показывает исходное выделение.
        case unknown     // Редактор не сообщает положение курсора.
    }

    enum Attempt {
        case waitingForFocus
        case posted(restore: () -> Void, progress: () -> Progress = { .ready })
        case failed
    }

    typealias Schedule = (Duration, @escaping @MainActor () -> Void) -> () -> Void

    private struct Request {
        let text: String
        let done: (Bool) -> Void
    }

    private let attempt: (String) -> Attempt
    private let now: () -> ContinuousClock.Instant
    private let schedule: Schedule
    private let frontmost: () -> pid_t?
    private let prepare: (pid_t) -> Bool
    private var attemptedEditors: Set<pid_t> = []
    private var editorDeadlines: [pid_t: ContinuousClock.Instant] = [:]
    private var queue: [Request] = []
    private var focusDeadline: ContinuousClock.Instant?
    private var focusRetry: (() -> Void)?
    private var pasteInFlight: (() -> Void)?

    init() {
        frontmost = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        prepare = DictationFocus.prepareEditor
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

    init(attempt: @escaping (String) -> Attempt,
         now: @escaping () -> ContinuousClock.Instant, schedule: @escaping Schedule,
         frontmost: @escaping () -> pid_t? = { nil }, prepare: @escaping (pid_t) -> Bool = { _ in false }) {
        self.frontmost = frontmost
        self.prepare = prepare
        self.attempt = attempt
        self.now = now
        self.schedule = schedule
    }

    @discardableResult
    func prepareActiveEditor() -> ContinuousClock.Instant? {
        // Electron waits two seconds after the last request. Asking every
        // 150 ms would keep resetting that timer. Start while listening and
        // try a new app only if the user switches destinations mid-phrase.
        guard let pid = frontmost() else { return nil }
        if attemptedEditors.insert(pid).inserted, prepare(pid) {
            editorDeadlines[pid] = now().advanced(by: .milliseconds(2500))
        }
        // Switching to an unrelated app must not extend its fallback timer.
        return editorDeadlines[pid]
    }

    func insert(_ text: String, done: @escaping (Bool) -> Void) {
        queue.append(Request(text: text, done: done))
        next()
    }

    func finish() {
        // While the microphone or model is running, a temporary focus change
        // can recover at any point. At completion keep the copy fallback
        // available promptly if no editable field gains focus.
        focusDeadline = now().advanced(by: .seconds(1))
        next()
    }

    private func next() {
        guard pasteInFlight == nil, focusRetry == nil, !queue.isEmpty else { return }
        // Paste buffered words together, retaining the original spaces.
        let text = queue.map(\.text).joined()
        switch attempt(text) {
        case .waitingForFocus:
            let editorDeadline = prepareActiveEditor()
            let delay = focusDeadline.map { deadline in
                min(.milliseconds(150), now().duration(to: max(deadline, editorDeadline ?? deadline)))
            }
                ?? .milliseconds(150)
            if delay <= .zero {
                complete(takeQueue(), inserted: false)
                return
            }
            focusRetry = schedule(delay) { [weak self] in
                self?.focusRetry = nil
                self?.next()
            }
        case .posted(let restore, let progress):
            // ⌘V уже отправлена. Повторное нажатие продублировало бы фразу.
            // До восстановления буфера следующая вставка остаётся в очереди.
            waitForPaste(takeQueue(), after: .milliseconds(500), until: now().advanced(by: .seconds(2)),
                         progress: progress, restore: restore)
        case .failed:
            // Posting can fail before any event was sent. Keep the text for
            // the next recognized fragment and make a final attempt at end.
            if focusDeadline != nil { complete(takeQueue(), inserted: false) }
        }
    }

    private func waitForPaste(_ posted: [Request], after delay: Duration, until deadline: ContinuousClock.Instant,
                              progress: @escaping () -> Progress, restore: @escaping () -> Void) {
        let cancel = schedule(delay) { [weak self] in
            guard let self else { return }
            let state = progress()
            let remaining = self.now().duration(to: deadline)
            if state != .ready, remaining > .zero {
                self.waitForPaste(posted, after: min(.milliseconds(150), remaining), until: deadline,
                                  progress: progress, restore: restore)
                return
            }
            self.pasteInFlight = nil
            restore()
            // Неизменившееся выделение после ожидания оставляет фразу доступной
            // по кнопке «Скопировать». Отсутствие данных AX само по себе
            // не означает, что вставка сорвалась.
            self.complete(posted, inserted: state != .unchanged)
            self.next()
        }
        pasteInFlight = { cancel(); restore() }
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
        attemptedEditors.removeAll()
        editorDeadlines.removeAll()
        focusRetry?()
        focusRetry = nil
        pasteInFlight?()
        pasteInFlight = nil
    }

    private static func post(_ text: String) -> Attempt {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { return .failed }
        guard DictationFocus.activeEditor() != nil else { return .waitingForFocus }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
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
        // The field and even the app can change while a clipboard provider
        // supplies its snapshot. Use whichever editor is active now.
        guard let editor = DictationFocus.activeEditor() else {
            restore()
            return .waitingForFocus
        }
        let chromium = NSRunningApplication(processIdentifier: editor.pid)?.bundleURL
            .map(DictationFocus.usesChromium) ?? false
        // Занятое окно не должно задерживать главный поток дольше интервала
        // опроса. Тайм-аут действует только на этот объект доступности.
        if chromium { AXUIElementSetMessagingTimeout(editor.field, 0.1) }
        let before = chromium ? DictationFocus.selection(in: editor.field) : nil
        // Пока редактор отвечал, пользователь мог скопировать что-то ещё
        // или переключиться на другое окно. Не вставляем чужие данные.
        guard board.changeCount == appliedCount else { return .failed }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == editor.pid else {
            restore()
            return .waitingForFocus
        }
        for event in [down, up] {
            event.flags = .maskCommand
            event.postToPid(editor.pid)
        }
        return .posted(restore: restore, progress: {
            // Chromium может отбросить уже прочитанную фразу, если к моменту
            // её применения изменилась версия буфера. Для обычных редакторов
            // сохраняем прежнюю задержку. Чужое копирование не отменяем.
            guard chromium, board.changeCount == appliedCount else { return .ready }
            guard let before, let current = DictationFocus.selection(in: editor.field) else { return .unknown }
            return before == current ? .unchanged : .ready
        })
    }
}
