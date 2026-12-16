import AVFoundation
import AuthenticationServices
import ActivityKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): text }
    }
}

enum AudioRetention {
    // Use this fallback only for fresh installs and users who have yet to
    // pick a duration. The same preference key preserves explicit choices.
    static let defaultDays = 365
}

/// The legacy preference had no account identifier. Carry it forward once
/// only for the session restored at launch. When signed out, a later OAuth
/// callback must never inherit an unidentified user's consent.
struct TextSyncPreferences {
    private static let key = "automaticSyncOwners"
    private let defaults: UserDefaults
    private var owners: Set<String>

    init(restoredAccountID: String?, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        owners = Set(defaults.stringArray(forKey: Self.key) ?? [])
        if defaults.object(forKey: Self.key) == nil, defaults.bool(forKey: "autoSync"),
           let restoredAccountID {
            set(true, for: restoredAccountID)
        }
        defaults.removeObject(forKey: "autoSync")
    }

    func enabled(for accountID: String) -> Bool { owners.contains(accountID) }

    mutating func set(_ enabled: Bool, for accountID: String) {
        if enabled { owners.insert(accountID) }
        else { owners.remove(accountID) }
        defaults.set(owners.sorted(), forKey: Self.key)
    }
}

struct Recording: Codable, Identifiable {
    let id: UUID
    var title: String
    // Следим за названием только у импортированных копий до первого
    // локального переименования. Старый индекс не различал эти два случая.
    var titleOwner: String?
    var created: Date
    // У старых карточек происхождение можно установить по имени местного
    // файла. Скачанная копия из кабинета не подтверждает дату записи.
    var originalDateKnown: Bool?
    var recordedAt: Double? {
        let local = audioFile == "voice.m4a" || audioFile?.hasPrefix("source.") == true
        return (originalDateKnown ?? local) ? created.timeIntervalSince1970 : nil
    }

    mutating func applyDate(_ entry: CloudEntry) {
        if let date = entry.recordedAt {
            created = Date(timeIntervalSince1970: date)
            originalDateKnown = true
        }
    }
    var duration: Double
    var audioFile: String?
    var localText: Transcript?
    var pendingEdits: [String: LibraryEdit]?
    var sharedTrashOwner: String?
    // Persist the intended owner before PUT. Its response can be lost even
    // when the next delta already contains the recording under its localId.
    var unconfirmedUploadOwner: String?
    var textSavedAt: Date?
    var audioCleanup: String?
    var deletedAt: Date?
    // Capture the source account before any asynchronous work. A different
    // account's opt-in never covers this file. Legacy and signed-out entries
    // decode as nil and are still available for an explicit manual transfer.
    var automaticSyncAccountID: String?
    // Server identifiers and cabinet copies are isolated by account. A sign-in
    // change must not expose another account's transcript or send it again.
    var cabinet: [String: CabinetCopy] = [:]
    var jobs: [String: String] = [:]
    // В старом индексе есть только ID. Само наличие задания ещё не означает,
    // что можно списать деньги. Словарь фиксируем в момент выбора «В облаке».
    struct CloudStart: Codable {
        let job: String
        let dictionary: TranscriptionDictionary
    }
    var cloudStarts: [String: CloudStart]?

    mutating func requestStart(_ job: String, owner: String, dictionary: TranscriptionDictionary) {
        jobs[owner] = job
        if cloudStarts == nil { cloudStarts = [:] }
        cloudStarts?[owner] = CloudStart(job: job, dictionary: dictionary)
    }

    mutating func takeStart(_ job: String, owner: String) -> TranscriptionDictionary? {
        guard jobs[owner] == job, cloudStarts?[owner]?.job == job else { return nil }
        return cloudStarts?.removeValue(forKey: owner)?.dictionary
    }

    mutating func clearJob(_ owner: String) {
        jobs[owner] = nil
        cloudStarts?[owner] = nil
    }

    var suppressedCabinet: Set<String> = []

    struct CabinetCopy: Codable {
        let id: String
        let version: Int
        let audio: Bool
        var documentVersion: Int? = nil
        let text: Transcript
    }

    // A cabinet copy is a cache, even in the trash. Keep locally recorded
    // sound, on-device transcripts and any other account's independent copies.
    static func clearCabinet(_ id: String, from items: inout [Recording]) {
        items = items.compactMap { original in
            var row = original
            let copy = row.cabinet.removeValue(forKey: id)
            let job = row.jobs[id]
            row.clearJob(id)
            row.suppressedCabinet.remove(id)
            row.pendingEdits?[id] = nil
            if row.sharedTrashOwner == id { row.sharedTrashOwner = nil }
            if row.unconfirmedUploadOwner == id { row.unconfirmedUploadOwner = nil }
            if row.titleOwner == id { row.titleOwner = nil }
            if row.automaticSyncAccountID == id {
                // nil would allow a later bulk transfer. Empty cannot match
                // a server ID, but still permits individual manual export.
                row.automaticSyncAccountID = ""
            }
            if copy != nil || job != nil {
                if row.audioFile == nil && row.localText == nil && row.cabinet.isEmpty && row.jobs.isEmpty {
                    return nil
                }
            }
            return row
        }
    }

    // Полученная из кабинета запись сохраняет название и иногда аудио.
    // Вместе с текстом скрываем их в другом профиле. Локальные оригиналы
    // без привязки и записи, уже доступные обоим профилям, сохраняются.
    func visible(to owner: String?) -> Bool {
        guard let owner else { return true }
        if cabinet[owner] != nil || jobs[owner] != nil { return true }
        if let source = automaticSyncAccountID, !source.isEmpty { return source == owner }
        return recordedAt != nil || localText != nil || cabinet.isEmpty
    }

    var hasText: Bool { localText != nil || !cabinet.isEmpty }

    // Bulk sync should not silently copy another account's records. An
    // individual "Отправить текст в кабинет" remains an explicit choice.
    func includedInSync(for accountID: String, automatic: Bool) -> Bool {
        if let source = automaticSyncAccountID { return source == accountID }
        return !automatic && cabinet.isEmpty && jobs.isEmpty && suppressedCabinet.isEmpty
    }
}

@MainActor
@Observable
final class Library: NSObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
    private(set) var items: [Recording] = []
    private(set) var capture: Capture?
    private(set) var playing: UUID?
    private(set) var playbackClock = 0.0
    private(set) var running: [UUID: String] = [:]
    private(set) var account: CloudAccount? {
        didSet {
            if oldValue?.accountId != account?.accountId {
                voice.stop()
                dictation = nil
            }
        }
    }
    private(set) var syncState: String?
    private var textSync: TextSyncPreferences?
    private(set) var modelActivity: ModelActivity?
    @ObservationIgnored private var modelDownload: Task<Void, Error>?
    private(set) var modelsReady = false
    private(set) var speakerModelReady = false
    // Активный запрос отмечен в running. Когда он завершился, его цена
    // или сообщение остаются в карточке, даже если открыта другая запись.
    private(set) var cloudStatus: [UUID: CloudStatus] = [:]
    var error: String?
    var notice: String?
    let voice = VoiceInput()
    var dictation: String?

    private let root: URL
    @ObservationIgnored private var cursors = LibraryCursors()
    let cloud = Cloud()
    let dictionary = DictionarySync()
    private let manager = FileManager.default
    private let models = ModelStore()
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var player: AVAudioPlayer?
    // При первой перемотке плеер загружается без запуска. SwiftUI должен
    // увидеть смену записи, даже если на обеих позиция равна нулю.
    private(set) var playbackID: UUID?
    @ObservationIgnored private var resumeAfterScrub: Bool?
    @ObservationIgnored private var captureTask: Task<Void, Never>?
    @ObservationIgnored private var playerTask: Task<Void, Never>?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var interruption: NSObjectProtocol?
    @ObservationIgnored private var captureStarting = false
    @ObservationIgnored private var recordingActivity: Activity<RecordingActivity>?
    @ObservationIgnored private var activityUpdate: Task<Void, Never>?

    struct Capture {
        let id: UUID
        let date: Date
        var elapsed = 0.0
        var level = 0.0
        var paused = false
    }
    enum CloudStatus {
        case ready(String)
        case message(String)

        var summary: String {
            switch self {
            case .ready: "Можно запустить в облаке"
            case .message(let text): text
            }
        }
    }

    func readyJob(_ id: UUID, owner: String) -> String? {
        guard case .ready(let job) = cloudStatus[id], item(id)?.jobs[owner] == job else { return nil }
        return job
    }

    override init() {
        #if DEBUG && targetEnvironment(simulator)
        // The disposable simulator must never open the user's index, restore
        // their session, start synchronization or register a microphone tap.
        if let scene = StorePreview.scene {
            root = StorePreview.root
            super.init()
            do {
                items = try StorePreview.recordings()
                if scene == .recording { capture = StorePreview.capture }
            } catch { self.error = error.localizedDescription }
            return
        }
        #endif
        root = URL.applicationSupportDirectory.appending(path: "Audio2TXT", directoryHint: .isDirectory)
        super.init()
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appending(path: "library.json")
            if manager.fileExists(atPath: url.path) {
                items = try JSONDecoder().decode([Recording].self, from: Data(contentsOf: url))
            }
            cursors.load(in: root)
            recoverCaptures()
        } catch { self.error = error.localizedDescription }
        account = cloud.restore()
        selectPreferences(account?.accountId)
        cloud.selectDictionary(dictionary, account: account, legacy: .legacy)
        textSync = TextSyncPreferences(restoredAccountID: account?.accountId)
        // Retry only local cleanup after an interrupted disk or Keychain
        // write. Never replay a destructive network request on launch.
        if self.error == nil {
            for id in UserDefaults.standard.stringArray(forKey: Self.cleanupKey) ?? [] {
                do { try finishDeletion(id) }
                catch { self.error = "Не удалось очистить данные удалённого аккаунта на iPhone." }
            }
        }
        refreshModels()
        // An interruption ends the current take so the app always keeps what it
        // has already recorded. The next take can start as soon as the OS permits.
        interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                guard let self else { return }
                if self.voice.active {
                    self.voice.stop()
                    self.notice = "Диктовка прервана. Включите её заново."
                    return
                }
                guard self.capture != nil else { return }
                self.stopCapture()
                self.notice = "Запись сохранена после прерывания."
            }
        }
    }

    private var scopedItems: [Recording] { items.filter { $0.visible(to: account?.accountId) } }
    var visible: [Recording] { scopedItems.filter { $0.deletedAt == nil }.sorted { $0.created > $1.created } }
    var trash: [Recording] { scopedItems.filter { $0.deletedAt != nil }.sorted { $0.created > $1.created } }
    func item(_ id: UUID) -> Recording? { items.first { $0.id == id && $0.visible(to: account?.accountId) } }
    func text(for item: Recording, preferCabinet: Bool = false) -> Transcript? {
        let remote = cachedCopy(item).map { $0.text.withCabinetVersion($0.documentVersion ?? $0.version) }
        return preferCabinet ? remote ?? item.localText : item.localText ?? remote
    }
    // Удаление в кабинете отключает ссылку, сохраняя загруженный текст
    // доступным в том же аккаунте, в том числе рядом с локальной версией.
    func cachedCopy(_ item: Recording) -> Recording.CabinetCopy? {
        account.flatMap { item.cabinet[$0.accountId] }
    }
    func cabinetCopy(_ item: Recording) -> Recording.CabinetCopy? {
        guard let owner = account?.accountId, !item.suppressedCabinet.contains(owner) else { return nil }
        return item.cabinet[owner]
    }
    func cabinetURL() -> URL { cloud.cabinet() }
    func editorURL(_ id: String) -> URL { cloud.editor(id) }

    private func audioFolder(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }
    func audioURL(_ item: Recording) -> URL? { item.audioFile.map { audioFolder(item.id).appending(path: $0) } }

    func prepareAudioExport(_ id: UUID) async throws -> URL {
        guard let item = item(id), item.deletedAt == nil, let source = audioURL(item) else {
            throw AppError.message("Аудиофайл этой записи больше недоступен.")
        }
        let title = item.title
        // The system can read the staged copy after the library has expired the
        // source. Copy on a worker because a long recording can be large.
        return try await Task.detached {
            try Self.stageAudioExport(source, title: title)
        }.value
    }

    nonisolated private static func stageAudioExport(_ source: URL, title: String) throws -> URL {
        let manager = FileManager.default
        let root = URL.temporaryDirectory.appending(path: "Audio2TXT-AudioExports", directoryHint: .isDirectory)
        let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let separators = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        let normalized = title.components(separatedBy: separators).joined(separator: " ")
        let stem = String(normalized.unicodeScalars.prefix(48)).trimmingCharacters(in: .whitespaces.union(.init(charactersIn: ".")))
        let name = folder.appending(path: stem.isEmpty ? "Аудиозапись" : stem)
        let target = source.pathExtension.isEmpty ? name : name.appendingPathExtension(source.pathExtension)

        // Share extensions can consume the URL after the sheet is dismissed.
        // Keep recent copies in temporary storage and discard old copies on use.
        let cutoff = Date().addingTimeInterval(-86_400)
        for old in (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let modified = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified < cutoff {
                try? manager.removeItem(at: old)
            }
        }
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try manager.copyItem(at: source, to: target)
            return target
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    private func save(_ changes: (inout [Recording]) -> Void) throws {
        var next = items
        changes(&next)
        // Write the complete new index atomically, then publish it to the UI.
        // On disk-full errors the previously persisted library is still valid.
        let data = try JSONEncoder().encode(next)
        try data.write(to: root.appending(path: "library.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        items = next
    }

    private func change(_ id: UUID, _ edit: (inout Recording) -> Void) throws {
        try save { entries in
            guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
            edit(&entries[index])
        }
    }

    private func report(_ operation: () throws -> Void) {
        do { try operation() } catch { self.error = error.localizedDescription }
    }

    func rename(_ item: Recording, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        report {
            try change(item.id) {
                $0.title = title
                $0.titleOwner = nil
                if let id = account?.accountId, cabinetCopy($0) != nil || $0.unconfirmedUploadOwner == id {
                    $0.enqueue(id) { $0.title = title }
                }
            }
        }
    }

    @discardableResult
    func removeFromPhone(_ item: Recording) -> Bool {
        do {
            let date = Date()
            try change(item.id) {
                $0.setTrashDate(date, account: account?.accountId)
            }
            if playbackID == item.id { closePlayer() }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func restore(_ item: Recording) {
        report {
            // В корзину не скачиваются правки. После восстановления
            // заново сверим связанные кабинеты, включая пропущенные удаления.
            for owner in item.cabinet.keys where item.sharedTrashOwner != owner {
                try cursors.commit(nil, for: owner, in: root)
            }
            try change(item.id) {
                $0.setTrashDate(nil, account: account?.accountId)
            }
        }
    }

    func erase(_ item: Recording) {
        report {
            // Remove audio first. If index persistence fails, the trash entry
            // remains visible and the operation can complete on a second tap.
            let folder = audioFolder(item.id)
            if manager.fileExists(atPath: folder.path) { try manager.removeItem(at: folder) }
            try save { $0.removeAll { $0.id == item.id } }
            cloudStatus[item.id] = nil
        }
    }

    func applyAudioRetention(days: Int, now: Date = .now) {
        for item in items where item.audioCleanup != nil { report { try finishAudioCleanup(item.id) } }
        guard days > 0 else { return }
        for item in visible {
            guard let name = item.audioFile, !name.hasPrefix("cabinet-"),
                  let saved = item.textSavedAt, item.hasText, running[item.id] == nil,
                  item.jobs.isEmpty, playing != item.id,
                  let expires = Calendar.current.date(byAdding: .day, value: days, to: saved), expires <= now else { continue }
            report {
                if playbackID == item.id { closePlayer() }
                // Persist the text and the deletion marker before touching the
                // audio. If iOS interrupts cleanup, the next foreground visit retries it.
                try change(item.id) {
                    $0.audioCleanup = name
                    $0.audioFile = nil
                }
                try finishAudioCleanup(item.id)
            }
        }
    }

    private func finishAudioCleanup(_ id: UUID) throws {
        guard let name = item(id)?.audioCleanup else { return }
        let file = audioFolder(id).appending(path: name)
        do { try manager.removeItem(at: file) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { /* Already removed. */ }
        try change(id) { $0.audioCleanup = nil }
    }

    func maintenance(retentionDays: Int) {
        let now = Date()
        // Shared trash waits for the server purge. Another device may
        // have restored the recording during a long offline interval.
        for item in trash where item.sharedTrashOwner == nil && item.deletedAt.map({ now.timeIntervalSince($0) >= 7 * 86400 }) == true {
            erase(item)
        }
        applyAudioRetention(days: retentionDays, now: now)
    }

    var automaticSyncEnabled: Bool {
        guard let id = account?.accountId else { return false }
        return textSync?.enabled(for: id) == true
    }

    func setAutomaticSync(_ enabled: Bool, for accountID: String) {
        guard account?.accountId == accountID else { return }
        textSync?.set(enabled, for: accountID)
        restartAutomaticSync()
    }

    @ObservationIgnored private var foreground = false

    func setForeground(_ active: Bool) {
        guard foreground != active else { return }
        foreground = active
        restartAutomaticSync()
    }

    // A single response may cover both local and remote edits. Apply the
    // acknowledged revision immediately, even when it predates our cursor.
    private func sendEdits(_ account: CloudAccount) async throws {
        let owner = account.accountId
        for row in items {
            guard let edit = row.pendingEdits?[owner] else { continue }
            try Task.checkCancellation()
            guard self.account?.accessToken == account.accessToken else { throw CancellationError() }
            let saved: CloudDocument
            if let link = row.cabinet[owner] {
                do {
                    saved = try await cloud.patch(edit, id: link.id, version: link.version, account: account)
                } catch let error as HTTPFailure where error.status == 404 {
                    // A device may have been offline until after the purge.
                    // Let the incoming deletion detach the row, never PUT it.
                    continue
                }
            } else if let document = row.localText {
                let date: Date?
                if case .move(let moved) = edit.trash { date = moved } else { date = nil }
                // A recording made and trashed offline must arrive in trash
                // directly. Do not briefly expose it in the active library.
                let first = try await cloud.saveText(id: row.id, title: row.title,
                    duration: Int((row.duration * 1000).rounded()), recordedAt: row.recordedAt,
                    document: document, trashedAt: date, account: account)
                if (edit.title != nil && first.title != edit.title) ||
                    (edit.trash != nil && (first.trashedAt == nil) != (date == nil)) {
                    // A previous PUT may already have succeeded before its
                    // response was lost. Reuse that job and its revision.
                    saved = try await cloud.patch(edit, id: first.id, version: first.version, account: account)
                } else {
                    saved = try await cloud.document(first.id, account: account)
                }
            } else { continue }
            try Task.checkCancellation()
            guard self.account?.accessToken == account.accessToken else { throw CancellationError() }
            try change(row.id) { row in
                row.acknowledge(edit, owner: owner)
                Self.apply(saved, to: &row, owner: owner)
            }
            if let local = edit.document, local != saved.document {
                self.error = "В кабинете текст изменился. Обе версии доступны в записи."
            }
        }
    }

    private func restartAutomaticSync() {
        dictionary.setAutomatic(automaticSyncEnabled && foreground)
        // Отмена прерывает и сон, и текущий сетевой запрос. При быстром
        // возврате дожидаемся освобождения syncState предыдущим запуском.
        let previous = syncTask
        previous?.cancel()
        syncTask = Task { [weak self] in
            await previous?.value
            guard let id = self?.account?.accountId else { return }
            while !Task.isCancelled, self?.foreground == true,
                  self?.account?.accountId == id, self?.automaticSyncEnabled == true {
                await self?.sync(for: id, automatic: true)
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
            }
        }
    }

    func bindRecordingActivity() {
        RecordingActivityActions.setPaused = { [weak self] id, paused in
            // An action can arrive after this take was saved. Match its ID and
            // apply the requested state, including on repeated button taps.
            guard let self, self.capture?.id == id else { return }
            self.setCapturePaused(paused)
        }
        RecordingActivityActions.stop = { [weak self] id in
            guard let self, self.capture?.id == id else { return }
            self.stopCapture()
        }
        // The app may have been killed while the system still held its card.
        // Library.init already recovered the partial audio from disk.
        let previous = Activity<RecordingActivity>.activities
        Task {
            for activity in previous { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    // Диктовка никогда не создаёт Recording, каталог, запись в очереди
    // синхронизации или capture.json, который восстановился бы при запуске.
    // Только обычная запись ниже использует механизм восстановления.
    func startVoiceInput(keyboard: Bool) async {
        guard capture == nil, !captureStarting, !voice.active else { return }
        guard models.hasRecognition else {
            error = "Скачайте модели в настройках Audio2TXT."
            return
        }
        captureStarting = true
        defer { captureStarting = false }
        guard await AVAudioApplication.requestRecordPermission() else {
            error = "Разрешите микрофон для Audio2TXT в настройках iPhone."
            return
        }
        closePlayer()
        do { try voice.start(in: self, keyboard: keyboard) }
        catch { self.error = error.localizedDescription }
    }

    func startCapture() async {
        guard capture == nil, !captureStarting, !voice.active else { return }
        captureStarting = true
        defer { captureStarting = false }
        let sourceAccountID = account?.accountId
        let allowed = await AVAudioApplication.requestRecordPermission()
        guard allowed else {
            error = "Разрешите микрофон для Audio2TXT в настройках iPhone."
            return
        }
        closePlayer()
        let id = UUID()
        let now = Date()
        let folder = audioFolder(id)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let entry = Recording(id: id, title: "Запись на iPhone · \(now.formatted(date: .abbreviated, time: .shortened))",
                                  created: now, originalDateKnown: true, duration: 0, audioFile: "voice.m4a", automaticSyncAccountID: sourceAccountID)
            // A sidecar survives if iOS kills the process after the file opens
            // and before the library index can be updated.
            try JSONEncoder().encode(entry).write(to: folder.appending(path: "capture.json"), options: .atomic)
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try audio.setActive(true)
            let recorder = try AVAudioRecorder(url: folder.appending(path: "voice.m4a"), settings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ])
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            guard recorder.record() else { throw AppError.message("Не удалось начать запись.") }
            self.recorder = recorder
            capture = Capture(id: id, date: now)
            if ActivityAuthorizationInfo().areActivitiesEnabled {
                recordingActivity = try? Activity.request(
                    attributes: RecordingActivity(recordingID: id),
                    content: ActivityContent(state: .init(startedAt: .now, pausedSeconds: nil), staleDate: nil),
                    pushType: nil)
            }
            captureTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, let recorder = self.recorder, self.capture != nil else { return }
                    if self.capture?.paused == false {
                        recorder.updateMeters()
                        self.capture?.elapsed = recorder.currentTime
                        self.capture?.level = max(0, min(1, (Double(recorder.averagePower(forChannel: 0)) + 55) / 55))
                    }
                    try? await Task.sleep(for: .milliseconds(90))
                }
            }
        } catch {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            self.error = error.localizedDescription
        }
    }

    func pauseOrResume() {
        guard let capture else { return }
        setCapturePaused(!capture.paused)
    }

    private func setCapturePaused(_ paused: Bool) {
        guard let recorder, let capture, capture.paused != paused else { return }
        if paused {
            let elapsed = recorder.currentTime
            recorder.pause()
            self.capture?.elapsed = elapsed
            self.capture?.level = 0
        } else {
            guard recorder.record() else {
                stopCapture()
                error = "Продолжить запись не удалось. Записанная часть сохранена."
                return
            }
        }
        self.capture?.paused = paused
        let elapsed = self.capture?.elapsed ?? 0
        let state = RecordingActivity.ContentState(
            startedAt: .now.addingTimeInterval(-elapsed), pausedSeconds: paused ? Int(elapsed) : nil)
        if let activity = recordingActivity {
            let previous = activityUpdate
            // Preserve tap order even if ActivityKit suspends an update.
            activityUpdate = Task {
                await previous?.value
                await activity.update(.init(state: state, staleDate: nil))
            }
        }
    }

    func stopCapture() {
        guard let capture, let recorder else { return }
        let pendingURL = audioFolder(capture.id).appending(path: "capture.json")
        let path = recorder.url
        recorder.stop()
        captureTask?.cancel()
        self.recorder = nil
        self.capture = nil
        if let activity = recordingActivity {
            recordingActivity = nil
            let previous = activityUpdate
            activityUpdate = Task {
                await previous?.value
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        do {
            var entry = try JSONDecoder().decode(Recording.self, from: Data(contentsOf: pendingURL))
            entry.duration = try AVAudioPlayer(contentsOf: path).duration
            guard entry.duration > 0 else { throw AppError.message("Запись не содержит аудио.") }
            try save { $0.append(entry) }
            try? manager.removeItem(at: pendingURL)
        } catch { self.error = error.localizedDescription }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        let message = error?.localizedDescription ?? "Не удалось записать аудио."
        Task { @MainActor [weak self] in self?.stopCapture(); self?.error = message }
    }

    private func recoverCaptures() {
        guard let folders = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for folder in folders {
            let sidecar = folder.appending(path: "capture.json")
            guard let data = try? Data(contentsOf: sidecar), var item = try? JSONDecoder().decode(Recording.self, from: data),
                  let audio = audioURL(item), let player = try? AVAudioPlayer(contentsOf: audio), player.duration > 0 else { continue }
            do {
                if self.item(item.id) == nil {
                    item.duration = player.duration
                    try save { $0.append(item) }
                }
                try? manager.removeItem(at: sidecar)
            } catch { self.error = error.localizedDescription }
        }
    }

    @discardableResult
    func importAudio(_ source: URL, title: String? = nil, id: UUID = UUID()) async -> Bool {
        if item(id) != nil { return true }
        let sourceAccountID = account?.accountId
        let granted = source.startAccessingSecurityScopedResource()
        defer { if granted { source.stopAccessingSecurityScopedResource() } }
        let folder = audioFolder(id)
        do {
            let asset = AVURLAsset(url: source)
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0, try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
                throw AppError.message("Файл не содержит доступной аудиодорожки.")
            }
            // Foreground callbacks can overlap during external import. Once the
            // metadata read returns, finish the disk write in one main-actor turn.
            if item(id) != nil { return true }
            let ext = source.pathExtension.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            let name = "source." + (ext.isEmpty ? "m4a" : ext)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appending(path: name)
            if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            try manager.copyItem(at: source, to: destination)
            let item = Recording(id: id, title: title ?? source.deletingPathExtension().lastPathComponent,
                                 created: .now, originalDateKnown: true, duration: duration, audioFile: name, automaticSyncAccountID: sourceAccountID)
            try save { $0.append(item) }
            return true
        } catch {
            if item(id) == nil { try? manager.removeItem(at: folder) }
            self.error = error.localizedDescription
            return false
        }
    }

    func openShareInbox() async {
        guard let group = manager.containerURL(forSecurityApplicationGroupIdentifier: "group.ru.audio2txt.ios") else { return }
        let inbox = group.appending(path: "Incoming", directoryHint: .isDirectory)
        let packages = (try? manager.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []
        for package in packages where !package.lastPathComponent.hasPrefix(".") {
            guard let id = UUID(uuidString: package.lastPathComponent),
                  let file = (try? manager.contentsOfDirectory(at: package, includingPropertiesForKeys: nil))?.first else { continue }
            // Keep the extension's UUID in the local index so a relaunch
            // after saving and before purging the inbox cannot duplicate a recording.
            if await importAudio(file, id: id) { try? manager.removeItem(at: package) }
        }
    }

    // Выбор позиции до первого Play подготавливает тот же плеер, но
    // не должен запускать звук. Во время записи сохраняем приоритет микрофона.
    private func preparePlayer(_ item: Recording) -> AVAudioPlayer? {
        guard capture == nil else { return nil }
        if voice.active {
            notice = "Для прослушивания сначала выключите диктовку."
            return nil
        }
        if playbackID == item.id { return player }
        closePlayer()
        guard let url = audioURL(item) else { return nil }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.prepareToPlay()
            audio.delegate = self
            player = audio
            playbackID = item.id
            return audio
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    private func pausePlayback(_ audio: AVAudioPlayer) {
        playerTask?.cancel()
        audio.pause()
        playbackClock = audio.currentTime
        playing = nil
    }

    private func startPlayback(_ audio: AVAudioPlayer, id: UUID) {
        guard audio.play() else {
            error = "Не удалось воспроизвести запись."
            return
        }
        playing = id
        playerTask?.cancel()
        playerTask = Task { [weak self] in
            while !Task.isCancelled, let self, self.playing == id {
                self.playbackClock = audio.currentTime
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    func play(_ item: Recording, from seconds: Double? = nil) {
        guard let audio = preparePlayer(item) else { return }
        // Явная команда плеера или переход по таймкоду заменяет жест.
        resumeAfterScrub = nil
        if let seconds { audio.currentTime = min(audio.duration, max(0, seconds)) }
        else if audio.isPlaying {
            pausePlayback(audio)
            return
        }
        startPlayback(audio, id: item.id)
    }

    func scrub(_ item: Recording, editing: Bool) {
        if editing {
            guard let audio = preparePlayer(item) else { return }
            // nil означает отсутствие жеста, false – перемотку на паузе.
            // Состояние запоминаем до остановки таймера и звука.
            resumeAfterScrub = audio.isPlaying
            if audio.isPlaying { pausePlayback(audio) }
        } else {
            // Закрытие плеера (например, при удалении) отменяет старый жест.
            guard playbackID == item.id, let player, let resume = resumeAfterScrub else { return }
            resumeAfterScrub = nil
            player.currentTime = playbackClock
            if resume { startPlayback(player, id: item.id) }
        }
    }

    func seek(_ item: Recording, to seconds: Double) {
        guard let audio = preparePlayer(item) else { return }
        playbackClock = min(audio.duration, max(0, seconds))
        // Во время перетаскивания меняется только счётчик. Для единичного
        // шага без жеста (например, VoiceOver) позиция применяется сразу.
        if resumeAfterScrub == nil { audio.currentTime = playbackClock }
    }

    #if DEBUG && targetEnvironment(simulator)
    // Проверяем фактический декодер отдельно от времени предпросмотра.
    var playbackProbe: (time: Double, playing: Bool) {
        (player?.currentTime ?? 0, player?.isPlaying ?? false)
    }
    #endif

    func showRecording(_ id: UUID?) {
        if let playbackID, playbackID != id { closePlayer() }
    }

    func closePlayer() {
        resumeAfterScrub = nil
        playerTask?.cancel()
        player?.stop()
        player = nil
        playbackID = nil
        playing = nil
        playbackClock = 0
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in self?.playing = nil; self?.playbackClock = 0 }
    }

    func refreshModels() {
        modelsReady = models.hasRecognition
        speakerModelReady = models.hasSpeakers
        if modelsReady, let channel = DictationChannel.shared {
            // Failed sharing still leaves native dictation usable. The panel
            // offers that route if the shared model is not available.
            Task.detached(priority: .utility) { [models] in try? models.shareRecognition(with: channel) }
        }
    }

    func cancelModelDownload() {
        modelDownload?.cancel()
    }

    @discardableResult
    func downloadModels(includeSpeakers: Bool = true) async -> Bool {
        let installed = await installModels { [models] updates in
            try await models.download(includeSpeakers: includeSpeakers, updates: updates)
        }
        return installed && modelsReady && (!includeSpeakers || speakerModelReady)
    }

    // Оба экрана управляют одной попыткой. Возвращаем её исход отдельно от
    // состояния диска, чтобы отмена у последнего файла не запустила расшифровку.
    func installModels(_ install: @escaping @Sendable (AsyncStream<ModelActivity>.Continuation) async throws -> Void) async -> Bool {
        guard modelDownload == nil else { return false }
        modelActivity = ModelActivity()
        // В карточке и настройках одно состояние. Медленный интерфейс
        // пропускает промежуточные байты, но не накапливает очередь задач.
        let (events, updates) = AsyncStream<ModelActivity>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let display = Task {
            for await state in events where state != modelActivity { modelActivity = state }
        }
        let download = Task { try await install(updates) }
        modelDownload = download
        let result = await withTaskCancellationHandler {
            await download.result
        } onCancel: {
            download.cancel()
        }
        // Дожидаемся последнего события до сброса прогресса. Иначе после
        // ошибки запоздалое обновление может навсегда выключить кнопку.
        updates.finish()
        await display.value
        refreshModels()
        modelActivity = nil
        modelDownload = nil
        // URLSession может вернуть URLError.cancelled вместо CancellationError.
        // Скрываем только ошибку заведомо отменённой попытки.
        guard !download.isCancelled else { return false }
        if case .failure(let failure) = result {
            error = failure.localizedDescription
            return false
        }
        return true
    }

    func transcribe(_ item: Recording, speakers: Bool) async {
        guard running[item.id] == nil, let file = audioURL(item) else { return }
        guard models.hasRecognition, !speakers || models.hasSpeakers else {
            error = "Сначала скачайте локальные модели в настройках Audio2TXT."
            return
        }
        running[item.id] = "Подготовка аудио"
        defer { running[item.id] = nil }
        if #available(iOS 26, *) {
            await BackgroundTranscription.shared.run { task in
                await self.saveLocalTranscript(item, file: file, speakers: speakers) { status, percent in
                    task?.updateTitle("Расшифровка Audio2TXT", subtitle: status)
                    task?.progress.completedUnitCount = Int64(percent)
                }
            }
        } else {
            _ = await saveLocalTranscript(item, file: file, speakers: speakers) { _, _ in }
        }
    }

    private func saveLocalTranscript(_ item: Recording, file: URL, speakers: Bool,
                                     report: @escaping @MainActor (String, Int) -> Void) async -> Bool {
        do {
            var displayedPercent = 0
            var displayedStatus = ""
            let owner = account?.accountId
            let document = try await LocalEngine.transcribe(file, models: models, speakers: speakers,
                                                          dictionary: dictionary.value) { status, percent in
                // A worker can emit a final model-loading event without a
                // fraction. Never move a job or the system indicator backwards.
                let percent = max(percent, displayedPercent)
                guard percent != displayedPercent || status != displayedStatus else { return }
                displayedPercent = percent
                displayedStatus = status
                self.running[item.id] = "\(status) \(percent)%"
                report(status, percent)
            }
            try Task.checkCancellation()
            try change(item.id) {
                $0.localText = document
                if let owner, let link = $0.cabinet[owner], !$0.suppressedCabinet.contains(owner) {
                    $0.enqueue(owner) {
                        $0.document = document
                        $0.baseDocumentVersion = link.documentVersion ?? link.version
                    }
                }
                $0.textSavedAt = .now
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    // Системный лист берёт куки только с разрешения iOS. Пароль остаётся
    // на сайте, а приложение получает один код и проверяет его вместе с PKCE.
    // Держим сессию до callback, чтобы при закрытии настроек вход не оборвался.
    private var loginSession: ASWebAuthenticationSession?
    func signIn() {
        report {
            let url = try cloud.beginSignIn()
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "ru.audio2txt.ios") { [weak self] url, error in
                Task { @MainActor in
                    guard let self else { return }
                    self.loginSession = nil
                    if let url {
                        await self.handleCallback(url)
                    } else {
                        self.cloud.cancelSignIn()
                        if let error, (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                            self.error = error.localizedDescription
                        }
                    }
                }
            }
            session.presentationContextProvider = self
            loginSession = session
            if !session.start() {
                loginSession = nil
                cloud.cancelSignIn()
                throw AppError.message("Не удалось открыть окно входа в Audio2TXT.")
            }
        }
    }
    func handleCallback(_ url: URL) async {
        do {
            if let result = try await cloud.finishSignIn(url) {
                let previous = account
                if previous?.accountId != result.accountId { closePlayer() }
                account = result
                cloud.selectDictionary(dictionary, account: result, legacy: .empty)
                selectPreferences(account?.accountId)
                cloudStatus.removeAll()
                restartAutomaticSync()
                if let previous, previous.accessToken != result.accessToken {
                    try? await cloud.revoke(previous)
                }
            }
        } catch { self.error = error.localizedDescription }
    }
    private static let cleanupKey = "deletedCabinetsPendingCleanup"

    private func finishDeletion(_ id: String) throws {
        textSync?.set(false, for: id)
        dictionary.forget(id)
        UserDefaults.standard.removeObject(forKey: "commonPreferences." + id)
        // The user may already be signed in to a different account by the
        // time the server replies. Never erase that session or its key.
        if account?.accountId == id {
            account = nil
            selectPreferences(nil)
            cloudStatus.removeAll()
            restartAutomaticSync()
            try cloud.forget()
        }
        UserDefaults.standard.removeObject(forKey: "commonPreferences.draft." + id)
        try cursors.commit(nil, for: id, in: root)
        try save { Recording.clearCabinet(id, from: &$0) }
        let ids = UserDefaults.standard.stringArray(forKey: Self.cleanupKey) ?? []
        UserDefaults.standard.set(ids.filter { $0 != id }, forKey: Self.cleanupKey)
    }

    func deleteAccount(for expected: String, password: String) async throws -> String {
        guard let target = account, target.accountId == expected else {
            throw AppError.message("Аккаунт изменился. Откройте настройки заново.")
        }
        let pending = try await cloud.deleteAccount(target, password: password)
        let ids = UserDefaults.standard.stringArray(forKey: Self.cleanupKey) ?? []
        UserDefaults.standard.set(ids + [expected], forKey: Self.cleanupKey)
        do { try finishDeletion(expected) }
        catch {
            return "Аккаунт удалён. Для очистки кэша освободите место и перезапустите приложение."
        }
        return pending ? "Аккаунт удалён. Сервер завершает удаление файлов." : "Аккаунт удалён."
    }

    func signOut() async {
        guard let previous = account else { return }
        // Stop local transfers before awaiting the server. A slow revoke must
        // neither keep the old timer alive nor clear a subsequent sign-in.
        do { try cloud.forget() }
        catch { self.error = error.localizedDescription; return }
        account = nil
        selectPreferences(nil)
        dictionary.select(nil)
        cloudStatus.removeAll()
        restartAutomaticSync()
        try? await cloud.revoke(previous)
    }

    func sendText(_ item: Recording, for accountID: String) async {
        guard !Task.isCancelled, let account, account.accountId == accountID,
              let item = self.item(item.id), item.deletedAt == nil,
              let text = item.localText, running[item.id] == nil else { return }
        running[item.id] = "Сохранение в кабинете"
        defer { running[item.id] = nil }
        do {
            try change(item.id) { $0.beginUpload(owner: accountID) }
            let saved = try await cloud.saveText(id: item.id, title: item.title,
                                                 duration: Int((item.duration * 1000).rounded()), recordedAt: item.recordedAt, document: text, account: account)
            guard !Task.isCancelled, self.account?.accountId == accountID else { return }
            let result = try await cloud.document(saved.id, account: account)
            try accept(result, account: account, match: item.id)
        } catch {
            if !Task.isCancelled, self.account?.accountId == accountID { self.error = error.localizedDescription }
        }
    }

    func sync(for accountID: String, automatic: Bool = false, notify: Bool = true) async {
        guard let account, account.accountId == accountID, syncState == nil else { return }
        syncState = "Синхронизация"
        defer { syncState = nil }
        do {
            var profileOK = false
            do { profileOK = try await syncProfile(account, automatic: automatic) }
            catch { try Task.checkCancellation() }
            guard self.account?.accessToken == account.accessToken else { return }
            try await sendEdits(account)
            // Сначала получаем удаления. Если запрос прерван, автоматическая
            // отправка не должна заново создавать удалённый пользователем текст.
            let start = cursors[accountID]
            let linked = Set(items.compactMap { row in
                row.suppressedCabinet.contains(accountID) ? nil : row.cabinet[accountID]?.id
            })
            let changes = try await cloud.changes(account: account, cursor: start)
            let removed = changes.removals(from: linked)
            var updates = [UUID: CloudEntry]()
            var documents = [(UUID?, CloudDocument)]()
            let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var byRemote = [String: UUID]()
            for row in items {
                if let id = row.cabinet[accountID]?.id { byRemote[id] = row.id }
                if let job = row.jobs[accountID] { byRemote[job] = row.id }
            }
            for var entry in changes.entries.values {
                try Task.checkCancellation()
                guard self.account?.accessToken == account.accessToken else { return }
                let match = (byRemote[entry.id] ?? entry.localId).flatMap { byID[$0] }
                if let match, match.deletedAt != nil, match.sharedTrashOwner != accountID { continue }
                if let match, entry.needsRecordedAt == true, let date = match.recordedAt,
                   match.includedInSync(for: accountID, automatic: automatic) {
                    entry = try await cloud.supplyDate(date, for: entry.id, account: account)
                }
                if let match, let copy = match.cabinet[accountID], copy.id == entry.id,
                   copy.version == entry.version, !match.suppressedCabinet.contains(accountID) {
                    // Дата и наличие аудио не меняют версию расшифровки.
                    if (entry.recordedAt != nil && entry.recordedAt != match.recordedAt)
                        || copy.audio != entry.audio || (match.titleOwner == accountID && match.title != entry.title) {
                        updates[match.id] = entry
                    }
                } else {
                    let result = try await cloud.document(entry.id, account: account)
                    documents.append((match?.id, result))
                }
            }
            try Task.checkCancellation()
            guard self.account?.accessToken == account.accessToken, start == cursors[accountID] else { return }
            // Одна атомарная запись индекса на весь пакет. Пока шла сеть,
            // пользователь мог менять локальные названия и удалять записи.
            if !updates.isEmpty || !documents.isEmpty || !removed.isEmpty {
                try save { rows in
                    var indices = [UUID: Int]()
                    for i in rows.indices {
                        let id = rows[i].id
                        indices[id] = i
                        if let copy = rows[i].cabinet[accountID] {
                            if removed.contains(copy.id) {
                                rows[i].pendingEdits?[accountID] = nil
                                if rows[i].sharedTrashOwner == accountID { rows[i].sharedTrashOwner = nil }
                                rows[i].suppressedCabinet.insert(accountID)
                            } else if let entry = updates[id], entry.id == copy.id {
                                rows[i].applyDate(entry)
                                rows[i].reconcileMetadata(entry, owner: accountID)
                                rows[i].cabinet[accountID] = .init(id: copy.id, version: copy.version,
                                                                  audio: entry.audio, documentVersion: entry.documentVersion, text: copy.text)
                            }
                        }
                    }
                    for (id, result) in documents {
                        if let id, let i = indices[id] {
                            guard rows[i].deletedAt == nil || rows[i].sharedTrashOwner == accountID,
                                  rows[i].suppressedCabinet.contains(accountID) == byID[id]?.suppressedCabinet.contains(accountID)
                                  else { continue }
                            Self.apply(result, to: &rows[i], owner: accountID)
                        } else if id == nil {
                            rows.append(Self.imported(result, owner: accountID))
                        }
                    }
                }
            }
            try cursors.commit(changes.nextCursor, for: accountID, in: root)
            for item in visible where item.localText != nil && item.cabinet[accountID] == nil &&
                !item.suppressedCabinet.contains(accountID) {
                guard !Task.isCancelled, self.account?.accountId == accountID else { return }
                if automatic && !automaticSyncEnabled { return }
                guard item.includedInSync(for: accountID, automatic: automatic) else { continue }
                await sendText(item, for: accountID)
            }
            if let playbackID, self.item(playbackID)?.deletedAt != nil { closePlayer() }
            if notify, !automatic, self.account?.accountId == accountID, self.error == nil {
                notice = profileOK ? "Синхронизация завершена." : "Записи синхронизированы. Словарь или настройки не обновились."
            }
        } catch {
            if !automatic, self.account?.accountId == accountID { self.error = error.localizedDescription }
        }
    }

    // У записи может оставаться предыдущий документ, пока новое задание
    // обрабатывается. Обновляем только копию документа.
    // Ссылка jobs[owner] живёт до завершения самого задания.
    static func apply(_ result: CloudDocument, to row: inout Recording, owner: String) {
        row.applyDate(result.entry)
        row.reconcileMetadata(result.entry, owner: owner)
        row.cabinet[owner] = .init(id: result.entry.id, version: result.entry.version,
                                   audio: result.entry.audio, documentVersion: result.entry.documentVersion, text: result.document)
        if row.textSavedAt == nil, !result.document.cues.isEmpty { row.textSavedAt = .now }
        row.suppressedCabinet.remove(owner)
    }

    private static func imported(_ result: CloudDocument, owner: String) -> Recording {
        var row = Recording(id: result.entry.localId ?? UUID(), title: result.entry.title,
                            created: Date(timeIntervalSince1970: result.entry.created),
                            duration: Double(result.entry.duration) / 1000, automaticSyncAccountID: owner)
        row.titleOwner = owner
        row.originalDateKnown = result.entry.recordedAt != nil
        apply(result, to: &row, owner: owner)
        return row
    }

    private func accept(_ result: CloudDocument, account: CloudAccount, match: UUID?) throws {
        guard self.account?.accountId == account.accountId else { return }
        if let id = match {
            try change(id) { Self.apply(result, to: &$0, owner: account.accountId) }
        } else {
            try save { $0.append(Self.imported(result, owner: account.accountId)) }
        }
    }

    func downloadAudio(_ item: Recording) async {
        guard let account, let copy = item.cabinet[account.accountId], copy.audio else { return }
        do {
            let temp = try await cloud.download(copy.id, account: account)
            defer { try? manager.removeItem(at: temp) }
            guard self.account?.accessToken == account.accessToken else { return }
            let folder = audioFolder(item.id)
            let file = "cabinet-\(UUID().uuidString).mp3"
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try manager.moveItem(at: temp, to: folder.appending(path: file))
            try change(item.id) { $0.audioFile = file }
        } catch { self.error = error.localizedDescription }
    }

    // Проверка статуса может продолжить ранее заказанный запуск. Создать
    // новое задание или возобновить старое без намерения может только «В облаке».
    func cloudTranscribe(_ item: Recording, for accountID: String, speakers: Bool?,
                         resume: String?) async {
        guard let account, account.accountId == accountID, running[item.id] == nil,
              let item = self.item(item.id), item.deletedAt == nil else { return }
        let snapshot = dictionary.value
        if let resume, readyJob(item.id, owner: accountID) != resume { return }
        cloudStatus[item.id] = nil
        running[item.id] = "Проверка задания"
        defer { running[item.id] = nil }
        do {
            let id: String
            if let existing = item.jobs[accountID] {
                id = existing
                if resume == id {
                    try change(item.id) { $0.requestStart(id, owner: accountID, dictionary: snapshot) }
                }
            } else {
                guard let speakers, let file = audioURL(item) else { return }
                running[item.id] = "Готовим аудио"
                id = try await AudioImport.withUploadAudio(from: file) { audio in
                    guard self.account?.accessToken == account.accessToken else { throw CancellationError() }
                    return try await cloud.upload(audio, title: item.title, recordedAt: item.recordedAt,
                                                  distinguishSpeakers: speakers, account: account) { [weak self] progress in
                        self?.running[item.id] = "\(Int(progress * 100))% · Отправляем аудио"
                    }
                }
                guard self.account?.accessToken == account.accessToken else { return }
                try change(item.id) { $0.requestStart(id, owner: accountID, dictionary: snapshot) }
            }
            for _ in 0..<90 {
                guard self.account?.accessToken == account.accessToken else { return }
                let job = try await cloud.job(id, account: account)
                guard self.account?.accessToken == account.accessToken,
                      self.item(item.id)?.jobs[accountID] == id, job.jobId == id else { return }
                switch job.state {
                case "done":
                    let result = try await cloud.document(id, account: account)
                    guard self.account?.accessToken == account.accessToken else { return }
                    try accept(result, account: account, match: item.id)
                    try change(item.id) { $0.clearJob(accountID) }
                    return
                case "priced":
                    guard job.priceKopecks != nil else {
                        throw AppError.message("Задание ещё не готово. Проверьте статус позже.")
                    }
                    // Удаляем разрешение в том же атомарном индексе ДО POST.
                    // Если пропал ответ или приложение закрыто, повторный GET
                    // не запустит задание второй раз. Нулевая цена допустима.
                    var requested: TranscriptionDictionary?
                    try change(item.id) { row in
                        if row.deletedAt == nil { requested = row.takeStart(id, owner: accountID) }
                    }
                    guard let requested else {
                        cloudStatus[item.id] = .ready(id)
                        return
                    }
                    running[item.id] = "Запускаем расшифровку…"
                    try await cloud.start(id, account: account, dictionary: requested)
                case "failed", "cancelled":
                    try change(item.id) { $0.clearJob(accountID) }
                    throw AppError.message(job.message)
                default:
                    running[item.id] = job.message
                    try await Task.sleep(for: .seconds(4))
                }
            }
            if self.account?.accessToken == account.accessToken {
                cloudStatus[item.id] = .message("Обработка продолжается. Проверьте статус задания.")
            }
        } catch {
            guard self.account?.accessToken == account.accessToken else { return }
            if let failure = error as? HTTPFailure, failure.status == 404,
               item.jobs[account.accountId] != nil {
                // A stale local job is cleared after the server disowns it.
                report { try change(item.id) { $0.clearJob(accountID) } }
            }
            cloudStatus[item.id] = .message(error.localizedDescription)
        }
    }
}

extension Library: ASWebAuthenticationPresentationContextProviding {
    // Кнопка входа расположена и в настройках, и в карточке записи. Используем
    // текущее окно приложения, в том числе когда настройки показаны модально.
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow ?? ASPresentationAnchor()
    }
}
