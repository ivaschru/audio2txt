import AppKit
import CoreAudio
import Darwin

@MainActor
final class MeetingDetector {
    var onMeeting: ((String) -> Void)?
    var onDismissMeeting: (() -> Void)?
    var isRecording = false {
        didSet { if isRecording { dismissSuggestion() } }
    }
    private var timer: Timer?
    private var suggestions = Suggestions()

    func setEnabled(_ enabled: Bool) {
        timer?.invalidate()
        timer = nil
        dismissSuggestion()
        suggestions = Suggestions()
        if enabled {
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.timer != nil else { return }
                    self.poll()
                }
            }
        }
    }

    func dismissSuggestion() {
        if suggestions.dismiss() { onDismissMeeting?() }
    }

    private func poll() {
        let running = microphoneApplications()
        switch suggestions.observe(running.map(\.id), recording: isRecording,
                                   now: ProcessInfo.processInfo.systemUptime) {
        case .show(let id):
            onMeeting?(running.first { $0.id == id }?.name ?? id)
        case .dismiss:
            onDismissMeeting?()
        case nil:
            break
        }
    }

    struct Suggestions {
        enum Action: Equatable { case show(String), dismiss }

        private var firstSeen: [String: TimeInterval] = [:]
        private var offered: Set<String> = []
        private var shownAt: TimeInterval?

        mutating func dismiss() -> Bool {
            guard shownAt != nil else { return false }
            shownAt = nil
            return true
        }

        mutating func observe(_ applications: [String], recording: Bool, now: TimeInterval) -> Action? {
            // Helpers of the same application share one identity. Keep its
            // original start time until all its microphone clients go away.
            let active = Set(applications)
            firstSeen = firstSeen.filter { active.contains($0.key) }
            offered.formIntersection(active)
            for bundle in applications where firstSeen[bundle] == nil { firstSeen[bundle] = now }

            if let shownAt, active.isEmpty || recording || now - shownAt >= 30 {
                _ = dismiss()
                return .dismiss
            }
            guard !recording, shownAt == nil,
                  let app = applications.first(where: { id in
                      !offered.contains(id) && now - (firstSeen[id] ?? now) >= 4
                  }) else { return nil }

            // Skipping and timing out suppress the same call until it releases
            // the microphone, so the prompt cannot repeatedly interrupt it.
            offered.insert(app)
            shownAt = now
            return .show(app)
        }
    }

    private static let ignoredPrefixes = [
        "com.apple.siri", "com.apple.assistant", "com.apple.corespeech", "com.apple.speechrecognitioncore",
        "com.apple.dictation", "com.apple.accessibility", "com.apple.voicememos", "com.apple.audio",
        "com.apple.coreaudio", "com.apple.controlcenter", "com.apple.systemsound", "com.apple.voicebankingd",
        "ru.audio2txt.macos", "com.stellakamikaze.cornetta",
    ]

    static func callApplication(bundle: String, path: String, fallback: String? = nil) -> String? {
        let identifier = bundle.lowercased()
        let executable = path.lowercased()
        // После сна macOS возобновляет AudioTap для визуализации звука плеера.
        // Core Audio помечает его как активный вход даже без микрофона.
        // Убираем только эту службу до сопоставления с приложением звонка.
        guard identifier != "com.apple.mediaremoteuiservice" else { return nil }

        // ReplayKit captures audio for screen recordings. CoreAudio sometimes
        // reports its executable instead of its bundle identifier.
        guard identifier != "com.apple.replayd", executable != "/usr/libexec/replayd",
              !identifier.isEmpty, !ignoredPrefixes.contains(where: identifier.hasPrefix) else { return nil }

        // These helpers either live in a different bundle namespace than their
        // regular app or share one ID between Electron distributions.
        if executable.contains("/yandex.telemost.app/") { return "ru.yandex.desktop.telemost" }
        if executable.contains("/g-space.app/") { return "ru.darkseer.gspace.desktop" }
        if ["avconferenced", "facetime", "telephonyutilities"].contains(where: identifier.contains) {
            return "com.apple.FaceTime"
        }
        if identifier.hasPrefix("com.apple.webkit") { return "com.apple.Safari" }
        for suffix in [".helper", ".framework.audioservice", ".audioservice"] {
            if let range = bundle.range(of: suffix, options: .caseInsensitive) {
                return String(bundle[..<range.lowerBound])
            }
        }
        return fallback ?? bundle
    }

    private func microphoneApplications() -> [(id: String, name: String)] {
        let root = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(root, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let status = objects.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(root, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return [] }

        let applications = NSWorkspace.shared.runningApplications
        var seen = Set<String>()
        var active: [(id: String, name: String)] = []
        for object in objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) {
            var input: UInt32 = 0
            var pid: pid_t = -1
            guard read(object, kAudioProcessPropertyIsRunningInput, &input), input > 0,
                  read(object, kAudioProcessPropertyPID, &pid), pid != getpid() else { continue }
            let process = NSRunningApplication(processIdentifier: pid)
            let identifier = processBundle(object) ?? process?.bundleIdentifier ?? ""
            let product = applications.filter {
                guard let id = $0.bundleIdentifier else { return false }
                return $0.activationPolicy == .regular && (identifier == id || identifier.hasPrefix(id + "."))
            }.max { ($0.bundleIdentifier?.count ?? 0) < ($1.bundleIdentifier?.count ?? 0) }
            guard let bundle = Self.callApplication(bundle: identifier, path: executablePath(pid),
                                                    fallback: product?.bundleIdentifier),
                  seen.insert(bundle.lowercased()).inserted else { continue }
            let app = applications.first { $0.bundleIdentifier?.caseInsensitiveCompare(bundle) == .orderedSame }
            let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
            let name = app?.localizedName ?? installed?.deletingPathExtension().lastPathComponent
                ?? bundle.split(separator: ".").last.map(String.init) ?? bundle
            active.append((bundle, name))
        }
        return active
    }

    private func processBundle(_ object: AudioObjectID) -> String? {
        // CoreAudio transfers ownership of this property. Consume the retained
        // value each poll so a long call cannot leak bundle strings.
        var value: Unmanaged<CFString>?
        guard read(object, kAudioProcessPropertyBundleID, &value) else { return nil }
        return value.map { $0.takeRetainedValue() as String }
    }

    private func executablePath(_ pid: pid_t) -> String {
        // The SDK defines PROC_PIDPATHINFO_MAXSIZE as 4 × MAXPATHLEN.
        // Swift cannot import that C expression macro.
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return "" }
        return String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
        var address = property(selector)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!) == noErr
        }
    }

    private func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
