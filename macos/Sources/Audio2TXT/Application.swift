import AppKit
import Combine
import Sparkle
import SwiftUI

@main
@MainActor
struct Application {
    static let recordingAccessRestartArgument = "--reopen-after-recording-access"

    static func main() {
        if CommandLine.arguments.dropFirst().first == "--transcribe-local" {
            MacTranscriber.runCommand(Array(CommandLine.arguments.dropFirst(2)))
        }
        if CommandLine.arguments.contains("--self-test") {
            do {
                try SelfTest.run()
                print("Audio2TXT capture mix and transcript checks passed")
                return
            } catch {
                fputs(error.localizedDescription + "\n", stderr)
                exit(1)
            }
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, SPUUpdaterDelegate,
                         @preconcurrency SPUStandardUserDriverDelegate {
    private let model = Library()
    private lazy var dictation = Dictation(models: model.models, dictionary: model.dictionary)
    private let onboarding = Onboarding()
    private let mainNavigation = MainWindowNavigation()
    private var canQuit: Bool { model.canQuit && !dictation.inProgress }
    private var canRestartForUpdate: Bool { canQuit && model.canRestartForUpdate }
    private var status: NSStatusItem!
    private var main: NSWindow?
    private var capture: NSPanel?
    private var recordingClock: Timer?
    private var recordingStopTime: AnyCancellable?
    private weak var recordingMenuItem: NSMenuItem?
    private var meeting: NSPanel?
    private var dictationPanel: DictationBadgePanel?
    private lazy var dictationBadgePosition = UserDefaults.standard.data(forKey: DictationBadgePosition.settingsKey)
        .flatMap { try? JSONDecoder().decode(DictationBadgePosition.self, from: $0) }
    private var dictationUpdates: AnyCancellable?
    private var hideDictationPanel: Task<Void, Never>?
    private var errors: AnyCancellable?
    private var recordingSetup: AnyCancellable?
    private var updates: SPUStandardUpdaterController!
    private let updateSchedule = UpdateSchedule()
    private var usingUpdateMirror = false
    private var updateReadiness: AnyCancellable?
    private var appearanceChanges: AnyCancellable?
    private var scaleChanges: AnyCancellable?
    private var showScheduledUpdate = false
    private var automaticInstall: (() -> Void)?
    private var deferredInstall: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = ApplicationMenu.make(settingsTarget: self, settingsAction: #selector(showSettings))
        updates = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        // Request the launch check before Sparkle's first scheduler cycle.
        // Sparkle schedules subsequent checks and owns the user's preference.
        if updates.updater.automaticallyChecksForUpdates {
            updates.updater.checkForUpdatesInBackground()
        }
        // A downloaded update can arrive while a recording or another local
        // operation is in progress. Recheck after the published state is set.
        updateReadiness = model.updateActivityChanges.sink { [weak self] in
            Task { @MainActor in self?.advanceUpdate() }
        }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu
        appearanceChanges = model.$theme.sink { theme in
            NSApp.appearance = theme.appearance
        }
        scaleChanges = model.$textScale.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.dictationPanel?.isVisible == true { self.refreshDictationPanel() }
                for panel in [self.capture, self.meeting].compactMap({ $0 }) where panel.isVisible {
                    self.fitFloatingPanel(panel, screen: panel.screen)
                }
            }
        }
        dictationUpdates = dictation.$phase.combineLatest(dictation.$feedback).sink { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshDictationPanel()
                self.advanceUpdate()
            }
        }
        updateIcon()
        model.startBackgroundMaintenance()
        model.onRecording = { [weak self] recording in
            self?.updateIcon()
            if recording { self?.showCapture() }
            else {
                self?.capture?.orderOut(nil)
                self?.showLibrary()
            }
        }
        model.onMeeting = { [weak self] name in self?.showMeeting(name) }
        model.onDismissMeeting = { [weak self] in self?.meeting?.orderOut(nil) }
        // Capture errors can occur while only the menu bar is visible. Bring
        // the alert's host window forward after publishing its new state.
        errors = model.$failure.compactMap { $0 }.sink { [weak self] _ in
            Task { @MainActor in self?.showMain() }
        }
        recordingSetup = model.$showRecordingSetup.removeDuplicates().filter { $0 }.sink { [weak self] _ in
            Task { @MainActor in self?.showMain() }
        }
        recordingStopTime = model.$recordingStoppedAt.compactMap { $0 }.sink { [weak self] _ in
            Task { @MainActor in self?.updateIcon() }
        }
        let defaults = UserDefaults.standard
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if let build, let window = UpdateWindowState.take(afterInstalling: build, from: defaults) {
            mainNavigation.showsSettings = window.showsSettings
            showMain(takingFocus: window.wasActive)
        } else if CommandLine.arguments.contains(Application.recordingAccessRestartArgument) {
            // The permissions button restarts the same build. Restore the
            // library even when a normal launch would stay in the menu bar.
            showLibrary()
        } else if !defaults.bool(forKey: "openedLibrary") {
            // Existing users can launch into the menu bar as before.
            // Recording permissions are requested when they choose to record or configure it.
            showLibrary()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Учитываем возврат в приложение на следующий день даже без перезапуска.
        UsageStatistics.shared.record(.active)
        dictation.refreshAccess()
        updateLibraryVisibility()
    }

    func applicationWillResignActive(_ notification: Notification) {
        model.setLibraryVisible(false)
        // Foreground edits may be unsaved. Give AppKit time to hand off focus
        // before deciding whether a silent restart can proceed.
        Task { @MainActor [weak self] in self?.advanceUpdate() }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        // AppKit учитывает сворачивание, скрытие окна и переход на другой
        // рабочий стол. Делегатом назначено только главное окно.
        updateLibraryVisibility()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        // AppKit hides a plain title bar in full screen. A native toolbar
        // gives AppKit a surface for the standard title and window buttons
        // when the pointer reveals the menu bar. The library supplies its
        // own actions, so the toolbar needs no items.
        window.toolbar = NSToolbar(identifier: "Audio2TXT.FullScreen")
        window.toolbarStyle = .unifiedCompact
    }

    func window(_ window: NSWindow,
                willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        // Keep macOS's menu and Dock behavior, and reveal the toolbar with
        // the menu bar so it never takes up a permanent row in the library.
        proposedOptions.union(.autoHideToolbar)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        // The regular window continues to use its original title bar.
        (notification.object as? NSWindow)?.toolbar = nil
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        // AppKit can reject entry while another Space animation is in flight.
        window.toolbar = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let main, notification.object as? NSWindow === main else { return }
        // Only closing the library returns to menu-bar mode. Minimizing,
        // hiding and switching Spaces must leave a way back through the Dock.
        ApplicationMenu.setLibraryOpen(false)
        model.setLibraryVisible(false)
    }

    private func updateLibraryVisibility() {
        let visible = NSApp.isActive && !mainNavigation.showsSettings && main?.occlusionState.contains(.visible) == true
        model.setLibraryVisible(visible)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain(on: screenAtPointer)
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task {
            for url in urls {
                if url.absoluteString == "ru.audio2txt.macos:/" {
                    showMain()
                } else if await model.handleSignInCallback(url) {
                    showMain()
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.canQuit {
            dictation.abort()
            return .terminateNow
        }
        if model.isRecording { showCapture() }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.flushTyping()
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return }
        // Sparkle normally asks AppKit to terminate. Save here so this also
        // covers the “install on quit” action and a manual DMG replacement.
        // An ordinary quit and launch with the same build stays in the menu bar.
        // The Dock policy follows opening and closing the main window, even
        // when macOS hides or minimizes it, or displays another Space.
        let window = NSApp.activationPolicy() == .regular ?
            UpdateWindowState(showsSettings: mainNavigation.showsSettings, wasActive: NSApp.isActive) : nil
        UpdateWindowState.save(window, beforeExiting: build, to: .standard)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let record = add(menu, model.isRecording ? "Остановить запись" : "Старт записи",
                         #selector(toggleCapture), icon: model.isRecording ? "stop.circle" : "record.circle")
        menu.autoenablesItems = false
        record.isEnabled = !model.captureBusy
        recordingMenuItem = model.isRecording ? record : nil
        if model.isRecording {
            updateRecordingClock()
            add(menu, "Показать статус записи", #selector(showCapture), icon: "waveform")
        }
        add(menu, "Открыть окно программы", #selector(openLibraryFromMenu), icon: "macwindow")
        add(menu, "Открыть папку записей", #selector(openRecordingsFolder), icon: "folder")
        menu.addItem(.separator())
        let preferences = add(menu, "Настройки…", #selector(showSettings), icon: nil)
        preferences.keyEquivalent = ","
        let autodetect = add(menu, "Автодетект встреч", #selector(toggleDetection), icon: nil)
        autodetect.state = model.detectionEnabled ? .on : .off
        if dictation.phase.canFinishCapture {
            add(menu, "Завершить диктовку", #selector(finishDictation), icon: nil)
        }
        if !dictation.lastText.isEmpty {
            let copy = add(menu, Dictation.copyMenuTitle, #selector(copyDictation), icon: nil)
            copy.isEnabled = !dictation.inProgress
        }
        menu.addItem(.separator())
        // AppKit sets aside an image column for the entire section when even
        // one row has an icon. Keep this section aligned with other settings.
        let check = add(menu, "Проверить обновления…", #selector(checkForUpdates), icon: nil)
        check.isEnabled = canQuit && updates.updater.canCheckForUpdates
        let auto = add(menu, "Устанавливать обновления автоматически", #selector(toggleAutomaticUpdates), icon: nil)
        auto.isEnabled = updates.updater.automaticallyChecksForUpdates && updates.updater.allowsAutomaticUpdates
        auto.state = updates.updater.updateMode == .automatic ? .on : .off
        menu.addItem(.separator())
        let quit = add(menu, "Закрыть Audio2TXT", #selector(quitApp), icon: nil)
        quit.isEnabled = model.canQuit
    }

    @discardableResult private func add(_ menu: NSMenu, _ text: String, _ action: Selector, icon: String?) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: action, keyEquivalent: "")
        item.target = self
        if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        menu.addItem(item)
        return item
    }

    private func updateIcon() {
        let recording = model.isRecording
        let label = model.recordingStoppedAt != nil ? "Audio2TXT · сохраняем запись" :
            (recording ? "Audio2TXT · идёт запись" : "Audio2TXT")
        status.length = recording ? NSStatusItem.variableLength : NSStatusItem.squareLength
        status.button?.image = statusLogo(recording: recording)
        status.button?.imagePosition = recording ? .imageLeading : .imageOnly
        status.button?.setAccessibilityLabel(label)
        status.button?.toolTip = label

        recordingClock?.invalidate()
        recordingClock = nil
        guard recording else {
            status.button?.title = ""
            status.button?.setAccessibilityValue(nil)
            return
        }

        updateRecordingClock()
        guard model.recordingStoppedAt == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateRecordingClock() }
        }
        // AppKit tracks native menus in a separate run-loop mode. One timer
        // advances both status labels even while the menu is being held open.
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
        recordingClock = timer
    }

    private func updateRecordingClock() {
        guard model.isRecording else { return }
        let value = clockLabel(model.recordingElapsed(at: .now))
        status.button?.title = value
        status.button?.setAccessibilityValue(value)
        recordingMenuItem?.title = model.recordingStoppedAt == nil ?
            "Остановить запись (\(value))" : "Сохраняем запись (\(value))"
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        guard canQuit, updates.updater.canCheckForUpdates else { return }
        updates.checkForUpdates(sender)
    }

    @objc private func toggleAutomaticUpdates() {
        updates.updater.automaticallyDownloadsUpdates.toggle()
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        UpdateSources.feed(mirrored: usingUpdateMirror)
    }

    func updater(_ updater: SPUUpdater, willScheduleUpdateCheckAfterDelay delay: TimeInterval) {
        // Sparkle adjusts its delay when it already has an update to resume.
        // Its scheduler is the authority for the date shown in Settings.
        updateSchedule.nextCheck = Date(timeIntervalSinceNow: delay)
    }

    func updaterWillNotScheduleUpdateCheck(_ updater: SPUUpdater) {
        updateSchedule.nextCheck = nil
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        // A manual or scheduled check supersedes the old planned date.
        updateSchedule.nextCheck = nil
        updateSchedule.phase = .checking
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        updateSchedule.phase = .available(item.displayVersionString)
    }

    func standardUserDriverWillShowModalAlert() {
        // Sparkle waits for the user to dismiss its error or "up to date"
        // alert before finishing the cycle. The check has already stopped.
        updateSchedule.phase = nil
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        updateSchedule.phase = .downloading(item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
        // Extraction also runs when Sparkle resumes a previously downloaded
        // package. Only the installer can tell us when it is ready to restart.
        updateSchedule.phase = .downloaded(item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        updateSchedule.phase = .installing
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        // Dismissal, cancellation and errors all end the cycle. A mirror
        // retry reports its own start through mayPerform just like GitHub.
        updateSchedule.phase = nil
        automaticInstall = nil
        deferredInstall = nil
        let finishedOnMirror = usingUpdateMirror
        usingUpdateMirror = false
        guard !finishedOnMirror, UpdateSources.mirrorCanHelp(with: error) else { return }

        // Let Sparkle unwind its driver before retrying. Keep the chosen
        // feed for the whole retry so the enclosure also comes from the
        // mirror. A later check always starts with GitHub again.
        Task { @MainActor [weak self] in
            guard let self, updater.canCheckForUpdates, !updater.sessionInProgress else { return }
            self.usingUpdateMirror = true
            switch updateCheck {
            case .updates: updater.checkForUpdates()
            case .updatesInBackground: updater.checkForUpdatesInBackground()
            case .updateInformation: updater.checkForUpdateInformation()
            @unknown default:
                self.usingUpdateMirror = false
            }
        }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock installHandler: @escaping () -> Void) -> Bool {
        guard updater.updateMode == .automatic else { return false }
        // Sparkle normally waits for the app to quit. Menu bar apps often
        // stay open for days, so request Sparkle's own silent relaunch once
        // the user has left the app and any local work has finished.
        automaticInstall = installHandler
        Task { @MainActor [weak self] in self?.advanceUpdate() }
        return true
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        // A recording may have started since the installer became ready.
        // Check again when Sparkle is actually about to terminate the app.
        guard !canRestartForUpdate else { return false }
        deferredInstall = installHandler
        updateSchedule.phase = .waitingForWork
        return true
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                               andInImmediateFocus immediateFocus: Bool) -> Bool {
        // In the checks-only mode we bring the standard window forward
        // ourselves. Sparkle retains control of prompts such as authorization.
        updates.updater.updateMode != .notify
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                  state: SPUUserUpdateState) {
        guard !handleShowingUpdate else { return }
        showScheduledUpdate = true
        advanceUpdate()
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        showScheduledUpdate = false
    }

    func standardUserDriverWillFinishUpdateSession() {
        showScheduledUpdate = false
    }

    private func advanceUpdate() {
        if showScheduledUpdate, canQuit {
            showScheduledUpdate = false
            // With a scheduled alert waiting, this API focuses that alert
            // instead of starting another network request.
            updates.updater.checkForUpdates()
        }
        // While Settings is in front, an automatic install deliberately
        // waits for the app to leave the foreground. Keep the reason current
        // if a recording or another operation starts or finishes meanwhile.
        if automaticInstall != nil {
            updateSchedule.phase = canRestartForUpdate ? .ready : .waitingForWork
        }
        guard canRestartForUpdate else { return }
        if let install = deferredInstall {
            deferredInstall = nil
            install()
        } else if !NSApp.isActive, updates.updater.updateMode == .automatic, let install = automaticInstall {
            automaticInstall = nil
            install()
        }
    }

    @objc private func toggleCapture() {
        Task { if model.isRecording { await model.stopRecording() } else { await model.startRecording() } }
    }
    @objc private func finishDictation() { dictation.finishCapture() }

    @objc private func copyDictation() { dictation.copyLastText() }

    @objc private func toggleDetection() { model.detectionEnabled.toggle() }
    @objc private func quitApp() { NSApp.terminate(nil) }
    @objc private func openRecordingsFolder() { model.openRecordingsFolder() }

    private var screenAtPointer: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
    }

    private func showMain(on requestedScreen: NSScreen? = nil, takingFocus: Bool = true) {
        if main == nil {
            let frame = NSRect(x: 0, y: 0, width: 1100, height: 690)
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.title = "Audio2TXT"
            window.delegate = self
            window.minSize = NSSize(width: 830, height: 570)
            window.isReleasedWhenClosed = false
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.contentViewController = NSHostingController(rootView: MainWindowView(
                model: model,
                dictation: dictation,
                onboarding: onboarding,
                navigation: mainNavigation,
                updater: updates.updater,
                updateSchedule: updateSchedule,
                restart: { [weak self] in self?.restartForRecordingAccess() },
                openSettings: { [weak self] in self?.showSettings() },
                backToLibrary: { [weak self] in self?.showLibrary() },
                checkForUpdates: { [weak self] in self?.checkForUpdates(nil) }
            ))
            window.center()
            window.setFrameAutosaveName("Audio2TXT.Library")
            main = window
        }
        guard let main else { return }
        // Launch stays LSUIElement so background recording and dictation
        // panels never create a Dock tile. The same window is reused on reopen.
        ApplicationMenu.setLibraryOpen(true)
        if let screen = requestedScreen ?? main.screen ?? screenAtPointer, !main.styleMask.contains(.fullScreen) {
            // A virtual or secondary display can still own the saved frame.
            // Move before activating so the menu opens on the clicked screen.
            if main.isMiniaturized { main.deminiaturize(nil) }
            let frame = libraryWindowFrame(main.frame, in: screen.visibleFrame, center: main.screen != screen)
            if frame != main.frame { main.setFrame(frame, display: false) }
        }
        if takingFocus {
            bringForward(main)
        } else {
            // A background update should restore the window without
            // making the user's current app lose keyboard focus.
            main.orderFrontRegardless()
        }
        // Настройки встроены в то же окно, поэтому при переходе между
        // страницами AppKit может не сообщить об изменении видимости.
        updateLibraryVisibility()
        if !mainNavigation.showsSettings {
            UserDefaults.standard.set(true, forKey: "openedLibrary")
            // A background capture error or an explicit permission request
            // can be what brought the library forward. Let its dialog lead.
            if !model.showRecordingSetup && model.failure == nil { onboarding.offerOnFirstVisit() }
        }
    }

    @objc private func showSettings() {
        if !mainNavigation.showsSettings {
            // A recording title editor can be the first responder when the
            // app-menu shortcut opens settings. Keep its draft in the library.
            main?.makeFirstResponder(nil)
            mainNavigation.showsSettings = true
        }
        showMain()
    }

    private func showLibrary() {
        mainNavigation.showsSettings = false
        showMain()
    }

    @objc private func openLibraryFromMenu() {
        mainNavigation.showsSettings = false
        showMain(on: screenAtPointer)
    }

    private func restartForRecordingAccess() {
        guard canQuit else {
            model.showRecordingSetup = false
            model.notice = "Сначала завершите запись или диктовку."
            return
        }
        // Wait for this app to exit before opening the same installed bundle.
        // Two instances must not load and write the same library during restart.
        // Pass the window request only to this launch. A later ordinary launch
        // should continue to use the normal menu bar behavior.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", """
            while kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done
            exec /usr/bin/open -a "$2" --args "$3"
            """, "audio2txt-relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
            Application.recordingAccessRestartArgument]
        do {
            try relaunch.run()
            NSApp.terminate(nil)
        } catch {
            model.showRecordingSetup = false
            model.failure = "Закройте Audio2TXT через меню в верхней панели и откройте снова."
        }
    }

    private func bringForward(_ window: NSWindow) {
        // Reorder the existing window before activating the app. Activating
        // first can bring macOS back to the Space where the library was left.
        if window.isVisible && !window.isOnActiveSpace { window.orderOut(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFrontRegardless()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func showCapture() {
        if capture == nil {
            let window = makeCapturePanel()
            // Скрытие не останавливает захват. Команда в строке меню снова
            // показывает этот же контроллер, в том числе при сохранении.
            window.contentViewController = NSHostingController(rootView: CaptureView(model: model) { [weak window] in
                window?.orderOut(nil)
            })
            capture = window
        }
        if let capture { fitFloatingPanel(capture) }
        capture?.orderFrontRegardless()
    }

    private func showMeeting(_ name: String) {
        let window = meeting ?? makeMeetingPanel()
        window.setAccessibilityLabel("Автодетект встреч")
        window.contentViewController = NSHostingController(rootView: MeetingView(model: model, name: name, start: { [weak self] in
            self?.toggleCapture()
        }, skip: { [weak self] in
            self?.model.skipMeetingSuggestion()
        }))
        // Size the borderless panel to the rendered card so a long app name
        // can wrap without clipping the recording and dismiss actions.
        meeting = window
        fitFloatingPanel(window)
        window.orderFrontRegardless()
    }

    private func refreshDictationPanel() {
        hideDictationPanel?.cancel()
        if dictation.phase == .idle && dictation.feedback == nil {
            if dictationPanel?.isDraggingBadge != true { dictationPanel?.orderOut(nil) }
            return
        }
        if dictationPanel == nil {
            let panel = DictationBadgePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                            backing: .buffered, defer: false)
            configureFloatingPanel(panel)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            // Keep the badge above the recording and meeting panels without
            // letting any of those windows move it away from its saved location.
            panel.level = .statusBar
            panel.setAccessibilityLabel("Диктовка Audio2TXT")
            panel.onDragStarted = { [weak self] in self?.hideDictationPanel?.cancel() }
            panel.onDragFinished = { [weak self, weak panel] screen in
                guard let self, let panel else { return }
                if let screen {
                    let position = DictationBadgePosition(frame: panel.frame, visible: screen.visibleFrame,
                                                          displayID: screen.dictationDisplayID)
                    self.dictationBadgePosition = position
                    UserDefaults.standard.set(try? JSONEncoder().encode(position),
                                              forKey: DictationBadgePosition.settingsKey)
                }
                self.refreshDictationPanel()
            }
            dictationPanel = panel
        }
        // Avoid resizing or dismissing the window under the user's pointer.
        // Finishing the drag refreshes the current state and its timeout.
        guard let panel = dictationPanel, !panel.isDraggingBadge else { return }
        let recovery: DictationBadge.RecoveryActions?
        if dictation.phase == .idle, dictation.undelivered != nil {
            // Leave time to recover every missing word. Close only after the
            // clipboard accepts the remainder or the user dismisses the card.
            recovery = .init(copy: { [weak self, weak panel] in
                if self?.dictation.copyUndeliveredText() == true { panel?.orderOut(nil) }
            }, dismiss: { [weak panel] in
                panel?.orderOut(nil)
            })
        } else {
            recovery = nil
        }
        panel.actionAreaHeight = recovery == nil ? 0 : DictationBadge.actionAreaHeight(model.textScale)
        panel.contentView = DictationBadgeHostingView(rootView: DictationBadge(
            phase: dictation.phase, feedback: dictation.feedback, scale: model.textScale, recovery: recovery,
            signal: { [weak self] in self?.dictation.signal ?? DictationSignal() }))
        positionDictationPanel(panel)
        panel.orderFrontRegardless()
        if dictation.phase == .idle && recovery == nil {
            hideDictationPanel = Task { [weak panel] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                panel?.orderOut(nil)
            }
        }
    }

    private func positionDictationPanel(_ panel: DictationBadgePanel) {
        if let view = panel.contentView { panel.setContentSize(view.fittingSize) }
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        // The default stays on the primary display. If a saved display is
        // disconnected, use the default temporarily without overwriting it.
        let savedScreen = dictationBadgePosition.flatMap { saved in
            screens.first { $0.dictationDisplayID == saved.displayID }
        }
        let position = savedScreen == nil ? .defaultPosition : dictationBadgePosition ?? .defaultPosition
        panel.setFrameOrigin(position.origin(for: panel.frame.size, in: (savedScreen ?? primary).visibleFrame))
    }

    private func makeMeetingPanel() -> NSPanel {
        let window = MeetingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.becomesKeyOnlyIfNeeded = true
        configureFloatingPanel(window)
        return window
    }

    private func makeCapturePanel() -> NSPanel {
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.setAccessibilityLabel("Запись Audio2TXT")
        configureFloatingPanel(window)
        return window
    }

    private func configureFloatingPanel(_ window: NSPanel) {
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    private func fitFloatingPanel(_ panel: NSPanel, screen existingScreen: NSScreen? = nil) {
        if let view = panel.contentViewController?.view { panel.setContentSize(view.fittingSize) }
        // The menu bar item can be anywhere, including near the middle of
        // a wide display. Drop the panel in the corner of the current screen.
        let mouse = NSEvent.mouseLocation
        guard let screen = existingScreen ?? NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                ?? NSScreen.main else { return }
        panel.setFrameTopLeftPoint(floatingPanelCorner(visible: screen.visibleFrame, size: panel.frame.size))
    }
}

func libraryWindowFrame(_ frame: NSRect, in visible: NSRect, center: Bool) -> NSRect {
    let width = min(frame.width, visible.width)
    let height = min(frame.height, visible.height)
    let x = center ? visible.midX - width / 2 : frame.minX
    let y = center ? visible.midY - height / 2 : frame.minY
    return NSRect(x: min(max(x, visible.minX), visible.maxX - width),
                  y: min(max(y, visible.minY), visible.maxY - height),
                  width: width, height: height)
}

func floatingPanelCorner(visible: NSRect, size: NSSize) -> NSPoint {
    let inset: CGFloat = 12
    return NSPoint(x: max(visible.minX + inset, visible.maxX - size.width - inset), y: visible.maxY - inset)
}

// Borderless windows cannot become key by default. Allow keyboard focus
// when needed without making the prompt interrupt the active call app.
private final class MeetingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

func statusLogo(recording: Bool) -> NSImage {
    let image = NSImage(size: NSSize(width: 19, height: 18), flipped: true) { rect in
        // AppKit supplies the menu bar tint. Alpha keeps the three strokes
        // distinct in both appearances, including when the item is selected.
        for (index, opacity) in [1.0, 0.79, 0.62].enumerated() {
            NSColor.black.withAlphaComponent(opacity).setFill()
            NSBezierPath(cgPath: logoPath(rect.size, index: index).cgPath).fill()
        }
        if recording {
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.maxX - 5, y: 1.5, width: 4.5, height: 4.5)).fill()
        }
        return true
    }
    image.isTemplate = true
    return image
}
