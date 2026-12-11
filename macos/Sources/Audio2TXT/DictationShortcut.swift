import AppKit
import Carbon.HIToolbox

struct DictationShortcut: Codable, Equatable {
    let code: UInt32
    let modifiers: UInt32
    let key: String

    var isFunctionModifier: Bool { code == UInt32(kVK_Function) }

    static func functionKeyPressed(in event: NSEvent) -> Bool? {
        guard event.type == .flagsChanged, Int(event.keyCode) == kVK_Function else { return nil }
        return event.modifierFlags.contains(.function)
    }

    private static func modifierMask(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.option) { mask |= UInt32(optionKey) }
        if flags.contains(.shift) { mask |= UInt32(shiftKey) }
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        return mask
    }

    init(functionFlags: NSEvent.ModifierFlags) {
        code = UInt32(kVK_Function)
        modifiers = Self.modifierMask(functionFlags)
        key = "Fn"
    }

    func functionChordPressed(in event: NSEvent) -> Bool? {
        guard isFunctionModifier, event.type == .flagsChanged else { return nil }
        if modifiers == 0 {
            // A bare Fn activates only on its own press. Releasing another
            // modifier while Fn stays down must not start a new dictation.
            return Self.functionKeyPressed(in: event).map { $0 && Self.modifierMask(event.modifierFlags) == 0 }
        }
        // Flags describe the whole chord after each key transition. Either
        // order of pressing works, and releasing either key ends a hold.
        return event.modifierFlags.contains(.function) && Self.modifierMask(event.modifierFlags) == modifiers
    }

    init?(_ event: NSEvent) {
        if event.type == .flagsChanged {
            guard Self.functionKeyPressed(in: event) == true else { return nil }
            self = Self(functionFlags: event.modifierFlags)
            return
        }
        let flags = event.modifierFlags
        let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9,
                            kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17,
                            kVK_F18, kVK_F19, kVK_F20]
        let code = Int(event.keyCode)
        let mask = Self.modifierMask(flags)

        let label: String
        if let n = functionKeys.firstIndex(of: code) {
            label = "F\(n + 1)"
        } else {
            // Reserve plain typing and Shift+letter for the focused app.
            guard !flags.intersection([.command, .control, .option]).isEmpty else { return nil }
            switch code {
            case kVK_Space: label = "Пробел"
            case kVK_Tab: label = "Tab"
            case kVK_Return: label = "Return"
            case kVK_Delete: label = "Delete"
            case kVK_LeftArrow: label = "←"
            case kVK_RightArrow: label = "→"
            case kVK_UpArrow: label = "↑"
            case kVK_DownArrow: label = "↓"
            default:
                guard let text = event.charactersIgnoringModifiers?.uppercased(),
                      !text.isEmpty, text.unicodeScalars.allSatisfy({ !$0.properties.isWhitespace && $0.value < 0xf700 }) else { return nil }
                label = text
            }
        }
        self.code = UInt32(code)
        modifiers = mask
        key = label
    }

    var title: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }
            .map(\.1).joined() + key
    }
}

struct FunctionShortcutAssignment {
    private var pending: DictationShortcut?
    private var heldModifiers: UInt32 = 0

    mutating func receive(_ event: NSEvent) -> DictationShortcut? {
        let fnPressed = DictationShortcut.functionKeyPressed(in: event)
        if fnPressed == false {
            defer { self = Self() }
            return pending
        }
        guard fnPressed == true || (pending != nil && event.modifierFlags.contains(.function)) else { return nil }
        let candidate = DictationShortcut(functionFlags: event.modifierFlags)
        // Keep the modifier combination even if the user lets go of those
        // keys before Fn. Only a new press can change the pending shortcut.
        if pending == nil || candidate.modifiers & ~heldModifiers != 0 { pending = candidate }
        heldModifiers = candidate.modifiers
        return nil
    }
}

struct DictationKeyState {
    private var held = false

    enum Action: Equatable { case start, finish }
    mutating func receive(pressed: Bool, hold: Bool, active: Bool) -> Action? {
        // A held key can repeat. The toggle mode reacts once per physical
        // press, and release ends a recording only in the hold mode.
        guard held != pressed else { return nil }
        held = pressed
        if pressed {
            return active ? (hold ? nil : .finish) : .start
        }
        return hold && active ? .finish : nil
    }
}

@MainActor
final class DictationHotKey {
    private static let signature: OSType = 0x4132_5458 // A2TX
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var localFunctionMonitor: Any?
    private var globalFunctionMonitor: Any?
    var onKey: ((Bool) -> Void)?

    func register(_ shortcut: DictationShortcut) -> Bool {
        unregister()
        if shortcut.isFunctionModifier {
            // Carbon only handles non-modifier hotkeys. The global AppKit
            // monitor sees events sent to other apps, the local one fills in
            // while Audio2TXT is focused. Neither listens to typed text.
            let handleFunction: (NSEvent) -> Void = { [weak self] event in
                if let pressed = shortcut.functionChordPressed(in: event) {
                    self?.onKey?(pressed)
                }
            }
            guard let monitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: handleFunction) else {
                return false
            }
            globalFunctionMonitor = monitor
            localFunctionMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                handleFunction(event)
                return event
            }
            return true
        }
        if handler == nil {
            var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
            }
            let status = events.withUnsafeMutableBufferPointer {
                InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                    guard let event, let context else { return OSStatus(eventNotHandledErr) }
                    var key = EventHotKeyID()
                    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                                   EventParamType(typeEventHotKeyID), nil,
                                                   MemoryLayout<EventHotKeyID>.size, nil, &key)
                    // Application-target events are delivered on AppKit's main
                    // thread. Other global registrations belong to their handlers.
                    return MainActor.assumeIsolated {
                        guard status == noErr, key.signature == DictationHotKey.signature, key.id == 1 else {
                            return OSStatus(eventNotHandledErr)
                        }
                        let owner = Unmanaged<DictationHotKey>.fromOpaque(context).takeUnretainedValue()
                        owner.onKey?(GetEventKind(event) == UInt32(kEventHotKeyPressed))
                        return noErr
                    }
                }, $0.count, $0.baseAddress, Unmanaged.passUnretained(self).toOpaque(), &handler)
            }
            guard status == noErr else { return false }
        }
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        return RegisterEventHotKey(shortcut.code, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &reference) == noErr
    }

    func unregister() {
        if let reference { UnregisterEventHotKey(reference) }
        reference = nil
        if let localFunctionMonitor { NSEvent.removeMonitor(localFunctionMonitor) }
        localFunctionMonitor = nil
        if let globalFunctionMonitor { NSEvent.removeMonitor(globalFunctionMonitor) }
        globalFunctionMonitor = nil
    }

    deinit {
        if let reference { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
        if let localFunctionMonitor { NSEvent.removeMonitor(localFunctionMonitor) }
        if let globalFunctionMonitor { NSEvent.removeMonitor(globalFunctionMonitor) }
    }
}
