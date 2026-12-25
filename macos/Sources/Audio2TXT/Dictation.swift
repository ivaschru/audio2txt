import AppKit
import ApplicationServices
import AVFoundation
import Combine

enum DictationStart: String, Codable, CaseIterable {
    case hold, toggle
    var title: String { self == .hold ? "Удерживать" : "По нажатию" }
}

enum DictationRetention: Int, Codable, CaseIterable {
    case immediately = 0, minute = 60, fiveMinutes = 300, halfHour = 1800, always = -1

    var title: String {
        switch self {
        case .immediately: "Сразу"
        case .minute: "Через 1 минуту"
        case .fiveMinutes: "Через 5 минут"
        case .halfHour: "Через 30 минут"
        case .always: "Держать в памяти"
        }
    }

    func delay(since finished: TimeInterval, now: TimeInterval) -> TimeInterval? {
        guard self != .always else { return nil }
        return max(0, finished + Double(rawValue) - now)
    }
}

struct DictationSettings: Codable, Equatable {
    var enabled = false
    var shortcut: DictationShortcut?
    var start = DictationStart.hold
    // Старый JSON содержит insertion, но ещё не содержит smartFormatting.
    // Optional даёт декодеру сохранить горячую клавишу, словарь и прочие поля.
    private var smartFormatting: Bool?
    var formatDictation: Bool {
        get { smartFormatting ?? true }
        set { smartFormatting = newValue }
    }
    var retention = DictationRetention.minute
    // Optional fields keep saved shortcuts readable when upgrading.
    var dictionarySpelling: String?

    static let key = "dictationSettings"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        // До перехода к общему словарю подсказки лежали рядом с быстрыми
        // клавишами. Сохраняем все остальные поля, включая старые замены.
        if var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           fields.removeValue(forKey: "dictionaryHints") != nil,
           let clean = try? JSONSerialization.data(withJSONObject: fields) {
            defaults.set(clean, forKey: key)
        }
        return saved
    }
}

extension TranscriptionDictionary {
    // Reuse the saved editor values even when the dictation shortcut is off.
    static var legacy: Self {
        let settings = DictationSettings.load()
        return Self(spelling: settings.dictionarySpelling ?? "")
    }
}

@MainActor
final class Dictation: ObservableObject {
    enum Phase: String {
        case idle = ""
        case permission = "Доступ к микрофону"
        case starting = "Подключаем микрофон"
        case listening = "Идёт диктовка"
        case recognizing = "Распознаём диктовку"

        var canFinishCapture: Bool { self == .permission || self == .starting || self == .listening }
    }

    struct Undelivered: Equatable {
        let text: String
        let isPartial: Bool

        init?(text: String, isPartial: Bool) {
            // Fragments carry the space that joins each one to the previous
            // fragment. Drop only that separator when copying a remainder.
            let remainder = isPartial && text.first == " " ? String(text.dropFirst()) : text
            guard !remainder.isEmpty else { return nil }
            self.text = remainder
            self.isPartial = isPartial
        }
    }

    private final class Session {
        let formatDictation: Bool
        var fragments: [String] = []
        var capture: DictationCapture?
        var finalSignal = DictationSignal()
        var pendingChunks = 0
        var pendingPastes = 0
        var inputClosed = false
        var postedText = false
        var undeliveredText = ""
        var completedRecognition = false

        init(formatDictation: Bool) {
            self.formatDictation = formatDictation
        }
    }

    @Published var preferences: DictationSettings {
        didSet {
            if let data = try? JSONEncoder().encode(preferences) {
                defaults.set(data, forKey: DictationSettings.key)
            }
            if oldValue.enabled != preferences.enabled || oldValue.shortcut != preferences.shortcut {
                if !preferences.enabled { abort() }
                configureShortcut()
            }
            if oldValue.retention != preferences.retention { scheduleUnload() }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var feedback: String?
    @Published private(set) var shortcutFeedback: String?
    @Published private(set) var lastText = ""
    @Published private(set) var undelivered: Undelivered?
    @Published private(set) var assigningShortcut = false
    @Published private(set) var canInsert = AXIsProcessTrusted()
    var inProgress: Bool { phase != .idle }

    // История принадлежит конкретному нажатию. Завершение старой сессии
    // не может дорисовать волну поверх следующей диктовки.
    var signal: DictationSignal { session?.capture?.signal ?? session?.finalSignal ?? DictationSignal() }
    var editorAvailable: Bool {
        FileManager.default.fileExists(atPath: models.appendingPathComponent("editor-v11.onnx").path)
    }

    var modelsAvailable: Bool {
        FileManager.default.fileExists(atPath: models.appendingPathComponent("ready").path)
    }

    private let defaults: UserDefaults
    private let models: URL
    private let worker: DictationWorker?
    private let hotkey = DictationHotKey()
    private let paste = DictationPaste()
    private var keyState = DictationKeyState()
    private var session: Session?
    private var keyMonitor: Any?
    private var functionAssignment = FunctionShortcutAssignment()
    private var lastFinished: TimeInterval?
    private var unloadTask: Task<Void, Never>?
    private var microphonePreparation: Task<DictationCapture.PreparedInput?, Never>?

    static let copyMenuTitle = "Скопировать последнюю диктовку"
    static let insertionFailureMessage = "Текст не вставился"
    static let partialInsertionFailureMessage = "Часть текста не вставилась"
    private static let microphonePermissionMessage = "Разрешите Audio2TXT доступ к микрофону в настройках macOS."

    private let dictionary: DictionarySync

    init(models: URL, dictionary: DictionarySync, defaults: UserDefaults = .standard) {
        self.dictionary = dictionary
        self.defaults = defaults
        self.models = models
        preferences = DictationSettings.load(from: defaults)
        worker = Bundle.main.url(forResource: "dictation", withExtension: "py", subdirectory: "Dictation").map {
            DictationWorker(models: models, script: $0)
        }
        hotkey.onKey = { [weak self] pressed in self?.keyChanged(pressed) }
        configureShortcut()
    }

    private func configureShortcut() {
        hotkey.unregister()
        keyState = DictationKeyState()
        shortcutFeedback = nil
        guard !assigningShortcut, preferences.enabled, let shortcut = preferences.shortcut else { return }
        if shortcut.isFunctionModifier && !AXIsProcessTrusted() {
            shortcutFeedback = "Для глобальной клавиши Fn разрешите Audio2TXT универсальный доступ."
        } else if !hotkey.register(shortcut) {
            shortcutFeedback = shortcut.isFunctionModifier ? "Не удалось подключить клавишу Fn."
                : "Эту клавишу уже использует система или другое приложение."
        } else {
            prepareMicrophone()
        }
    }

    func assignShortcut() {
        guard !assigningShortcut, !inProgress else { return }
        assigningShortcut = true
        shortcutFeedback = nil
        hotkey.unregister()
        // Listen only inside this app while the shortcut button is armed.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .flagsChanged {
                // Wait for Fn release so Fn+F1 still assigns F1 on keyboards
                // where the top row defaults to brightness and media keys.
                if let shortcut = self.functionAssignment.receive(event) { self.acceptShortcut(shortcut) }
                return DictationShortcut.functionKeyPressed(in: event) == nil ? event : nil
            }
            self.functionAssignment = FunctionShortcutAssignment()
            if event.keyCode == 53 { self.finishShortcutAssignment(); return nil }
            guard let shortcut = DictationShortcut(event) else {
                self.shortcutFeedback = "Нажмите Fn, F1–F20 или сочетание с ⌘, ⌥ либо ⌃."
                return nil
            }
            self.acceptShortcut(shortcut)
            return nil
        }
    }

    private func acceptShortcut(_ shortcut: DictationShortcut) {
        // Check Carbon collisions even with dictation off. Fn shortcuts use
        // flag events and can be saved before Accessibility is granted.
        guard shortcut.isFunctionModifier || hotkey.register(shortcut) else {
            shortcutFeedback = "Эту клавишу уже использует система или другое приложение."
            return
        }
        preferences.shortcut = shortcut
        finishShortcutAssignment()
    }

    func finishShortcutAssignment() {
        guard assigningShortcut else { return }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        functionAssignment = FunctionShortcutAssignment()
        assigningShortcut = false
        configureShortcut()
    }

    func refreshAccess() {
        prepareMicrophone()
        let trusted = AXIsProcessTrusted()
        guard canInsert != trusted else { return }
        canInsert = trusted
        if preferences.shortcut?.isFunctionModifier == true { configureShortcut() }
    }

    func requestInsertionAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        refreshAccess()
    }

    private func keyChanged(_ pressed: Bool) {
        let action = keyState.receive(pressed: pressed, hold: preferences.start == .hold, active: phase.canFinishCapture)
        switch action {
        case .start:
            if phase == .idle { begin() }
        case .finish:
            finishCapture()
        case nil:
            break
        }
    }

    private func prepareMicrophone() {
        guard microphonePreparation == nil, preferences.enabled, preferences.shortcut != nil,
              !phase.canFinishCapture, modelsAvailable,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        // Preparing the input can take hundreds of milliseconds. Do it
        // off the main thread. Only a live dictation session starts capture.
        microphonePreparation = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil }
            return DictationCapture.PreparedInput.prepare()
        }
    }

    private func begin() {
        feedback = nil
        guard let worker, modelsAvailable else {
            feedback = "Скачайте локальную модель в настройках диктовки."
            return
        }
        undelivered = nil
        let session = Session(formatDictation: preferences.formatDictation && editorAvailable)
        // Freeze both fields before asking for microphone access. In this
        // path the worker performs the only spelling pass on stable text.
        let terms = dictionary.value
        self.session = session
        unloadTask?.cancel()
        unloadTask = nil
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startCapture(session, terms: terms, worker: worker)
        case .notDetermined:
            phase = .permission
            Task { [weak self, weak session] in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard let self, let session, self.session === session else { return }
                if granted {
                    self.startCapture(session, terms: terms, worker: worker)
                } else {
                    self.fail(Self.microphonePermissionMessage)
                }
            }
        default:
            fail(Self.microphonePermissionMessage)
        }
    }

    private func startCapture(_ session: Session, terms: TranscriptionDictionary, worker: DictationWorker) {
        phase = .starting
        let preparation = microphonePreparation
        Task { [weak self, weak session] in
            let prepared = await preparation?.value
            // Releasing the shortcut or disabling dictation while permission
            // or audio preparation is pending ends this particular gesture.
            guard let self, let session, self.session === session else { return }
            self.microphonePreparation = nil
            let onChunk: (DictationChunk) -> Void = { [weak self, weak session] chunk in
                guard let self, let session, self.session === session else { return }
                self.decode(chunk, session: session)
            }
            let interrupted: (String) -> Void = { [weak self, weak session] message in
                guard let self, let session, self.session === session, session.capture != nil else { return }
                self.fail(message)
            }
            do {
                if let engine = prepared?.engineForCurrentDevice() {
                    let capture = DictationCapture(engine: engine, onChunk: onChunk)
                    // Core Audio can reconfigure the input even without a
                    // device change. Rebuild the graph if the cached one fails.
                    if (try? capture.start(onInterruption: interrupted)) != nil { session.capture = capture }
                }
                if session.capture == nil {
                    let capture = DictationCapture(onChunk: onChunk)
                    try capture.start(onInterruption: interrupted)
                    session.capture = capture
                }
                self.phase = .listening
                self.paste.prepareActiveEditor()
                worker.warm(spelling: terms.spelling, smart: session.formatDictation) { [weak self, weak session] result in
                    guard let self, let session, self.session === session else { return }
                    if case .failure(let error) = result { self.fail(error.localizedDescription) }
                }
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    func finishCapture() {
        guard let session else { return }
        guard let capture = session.capture else {
            // An unfinished startup will see that this gesture has ended.
            self.session = nil
            phase = .idle
            scheduleUnload()
            return
        }
        session.finalSignal = capture.signal
        session.capture = nil
        phase = .recognizing
        capture.stop(flush: true) { [weak self, weak session] in
            guard let self, let session, self.session === session else { return }
            session.inputClosed = true
            self.finishIfReady(session)
        }
        prepareMicrophone()
    }

    private func decode(_ chunk: DictationChunk, session: Session) {
        session.pendingChunks += 1
        worker?.recognize(chunk) { [weak self, weak session] result in
            guard let self, let session, self.session === session else { return }
            session.pendingChunks -= 1
            switch result {
            case .success(let text):
                if !text.isEmpty {
                    // The spelling pass can split a fragment before a
                    // pending phrase. Its reply already owns all spaces.
                    session.fragments.append(text)
                }
                self.finishIfReady(session)
            case .failure(let error):
                self.fail(error.localizedDescription)
            }
        }
    }

    private func deliver(_ text: String, session: Session) {
        session.pendingPastes += 1
        paste.insert(text) { [weak self, weak session] inserted in
            guard let self, let session, self.session === session else { return }
            session.pendingPastes -= 1
            if inserted { session.postedText = true }
            else { session.undeliveredText += text }
            self.finishIfReady(session)
        }
    }

    private func finishIfReady(_ session: Session) {
        guard session.inputClosed, session.pendingChunks == 0 else { return }
        if !session.completedRecognition {
            session.completedRecognition = true
            // Дождались последнего блока и закрытия входа. Вставляем фразу целиком.
            // Считаем только её итог до возможного повторного входа из paste.
            UsageStatistics.shared.record(session.fragments.isEmpty ? .dictationError : .dictationOK)
            lastFinished = ProcessInfo.processInfo.systemUptime
            let text = session.fragments.joined()
            if !text.isEmpty { lastText = text }
            paste.finish()
            if !text.isEmpty { deliver(text, session: session); return }
        }
        // The last failed batch can complete synchronously inside finish().
        guard self.session === session, session.pendingPastes == 0 else { return }
        undelivered = Undelivered(text: session.undeliveredText, isPartial: session.postedText)
        if session.fragments.isEmpty {
            feedback = "Речь не распознана."
        } else if let undelivered {
            feedback = undelivered.isPartial ? Self.partialInsertionFailureMessage : Self.insertionFailureMessage
        } else {
            feedback = nil
        }
        self.session = nil
        paste.cancel()
        phase = .idle
        scheduleUnload()
    }

    private func fail(_ message: String) {
        if let session, !session.completedRecognition { UsageStatistics.shared.record(.dictationError) }
        if let session, !session.fragments.isEmpty { lastText = session.fragments.joined() }
        abort()
        feedback = message
    }

    func copyLastText() {
        guard !inProgress, !lastText.isEmpty else { return }
        _ = copy(lastText)
    }

    @discardableResult
    func copyUndeliveredText() -> Bool {
        guard !inProgress, let undelivered else { return false }
        return copy(undelivered.text)
    }

    private func copy(_ text: String) -> Bool {
        paste.cancel()
        let board = NSPasteboard.general
        board.clearContents()
        return board.setString(text, forType: .string)
    }

    private func scheduleUnload() {
        unloadTask?.cancel()
        unloadTask = nil
        guard session == nil, let lastFinished, let worker,
              let delay = preferences.retention.delay(since: lastFinished, now: ProcessInfo.processInfo.systemUptime)
        else { return }
        if delay == 0 {
            self.lastFinished = nil
            worker.unload()
        } else {
            unloadTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.lastFinished = nil
                worker.unload()
            }
        }
    }

    func abort() {
        session?.capture?.stop(flush: false)
        session = nil
        microphonePreparation?.cancel()
        microphonePreparation = nil
        unloadTask?.cancel()
        unloadTask = nil
        lastFinished = nil
        worker?.abort()
        paste.cancel()
        phase = .idle
    }
}
