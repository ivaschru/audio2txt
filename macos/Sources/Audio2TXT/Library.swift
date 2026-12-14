import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

struct Item: Codable, Identifiable {
    var id = UUID()
    var title: String
    var created = Date()
    var duration: Double
    var audioFile: String?
    var localText: Transcript?
    var pendingEdits: [String: LibraryEdit]?
    var sharedTrashOwner: String?
    // Persist the intended owner before PUT. Its response can be lost even
    // when the next delta already contains the recording under its localId.
    var unconfirmedUploadOwner: String?
    var cabinetTexts: [String: Transcript] = [:]
    var accountScope: String?
    // Keep originals visible locally without automatically uploading them
    // under a different account after sign-out.
    var sourceAccountID: String?
    // Локальное переименование разрывает связь с заголовком кабинета.
    // Для старых индексов неизвестно, было ли оно, их имена сохраняем.
    var followsCabinetTitle: Bool?
    // У старых копий из кабинета created — время загрузки. Храним отдельно
    // подтверждённую дату, чтобы при повторной отправке скачанного аудио
    // не выдать это время за дату создания. Старый индекс читается без поля.
    var cabinetRecordedAt: Double?
    var links: [String: Remote] = [:]
    var cloudJobs: [String: String] = [:]
    // Optional fields keep old library.json files readable. A trashed item's
    // server ID stays in the index so pulling the account cannot recreate it.
    var trashedAt: Date?
    // Older versions saved when a record entered the trash, but offered
    // indefinite retention. Missing expiry identifies entries owed a grace period.
    var trashExpiresAt: Date?
    var eraseRequested: Bool?
    var erasedAt: Date?
    var removedCabinetOwners: Set<String>?
    // При удалении из кабинета ссылка исчезает, но сохранённая на Mac
    // копия должна по-прежнему учитывать ручную разбивку редактора.
    var detachedCabinetVersions: [String: Int]?
    var transcriptionSavedAt: Date?
    // Persist exact app-owned names when the index stops offering playback.
    // If file removal is interrupted, the same cleanup can finish later.
    var audioCleanup: [String]?

    struct Remote: Codable {
        let id: String
        var version: Int
        var audio: Bool
        var documentVersion: Int? = nil
    }

    var durationMs: Int { Int((duration * 1000).rounded()) }

    // Bulk transfers must never move a local copy from one account to
    // another. Legacy unbound files can still be sent by a manual sync.
    func includedInSync(for owner: String, automatic: Bool) -> Bool {
        guard accountScope == nil, localText != nil, links[owner] == nil,
              removedCabinetOwners?.contains(owner) != true else { return false }
        if let sourceAccountID { return sourceAccountID == owner }
        return !automatic && links.isEmpty && cloudJobs.isEmpty && removedCabinetOwners?.isEmpty != false
    }

    // В API, в отличие от JSONEncoder для Date, начало отсчёта — 1970 год.
    var recordedAt: Double? {
        accountScope == nil ? created.timeIntervalSince1970 : cabinetRecordedAt
    }

    func missingDate(for entry: CloudEntry) -> Double? {
        // Только исходная библиотека знает дату старой записи. Скачивание
        // cabinet.mp3 или локальная расшифровка копии её не подтверждает.
        guard accountScope == nil, entry.needsRecordedAt == true else { return nil }
        return recordedAt
    }

    mutating func applyRecordedAt(_ entry: CloudEntry) {
        guard accountScope != nil, let date = entry.recordedAt else { return }
        cabinetRecordedAt = date
        created = Date(timeIntervalSince1970: date)
    }

    // Правка даты и удаление аудио не обязаны увеличивать версию текста.
    func needsMetadata(_ entry: CloudEntry, owner: String) -> Bool {
        let newDate = accountScope != nil && entry.recordedAt != nil && cabinetRecordedAt != entry.recordedAt
        return newDate || links[owner]?.audio != entry.audio
            || (followsCabinetTitle == true && accountScope == owner && title != entry.title)
    }

    mutating func applyMetadata(_ entry: CloudEntry, owner: String) {
        if followsCabinetTitle == true && accountScope == owner { title = entry.title }
        applyRecordedAt(entry)
        links[owner]?.audio = entry.audio
        reconcileMetadata(entry, owner: owner)
    }

    mutating func apply(_ result: CloudDocument, owner: String) {
        let entry = result.entry
        // У оригинала остаётся локальное имя, у копии — название из кабинета.
        if followsCabinetTitle == true && accountScope == owner { title = entry.title }
        applyRecordedAt(entry)
        if audioFile == nil { duration = Double(entry.duration) / 1000 }
        reconcileMetadata(entry, owner: owner)
        links[owner] = Remote(id: entry.id, version: entry.version, audio: entry.audio,
                              documentVersion: entry.documentVersion)
        cabinetTexts[owner] = result.document
        detachedCabinetVersions?.removeValue(forKey: owner)
        removedCabinetOwners?.remove(owner)
        // Sync can return an earlier transcript while a new job awaits its
        // price confirmation. Only the matching result retires that job.
        if cloudJobs[owner] == entry.id {
            transcriptionSavedAt = Date()
            cloudJobs.removeValue(forKey: owner)
        }
    }

    mutating func moveToTrash(at date: Date) {
        trashedAt = date
        trashExpiresAt = date.addingTimeInterval(Self.trashLifetime)
    }

    static let trashDays = 7
    static var trashLifetime: TimeInterval { TimeInterval(trashDays * 24 * 60 * 60) }
}

// Тесты перемотки используют тот же путь, что и плеер библиотеки. В CI
// им не нужен звуковой выход, а каждую установку позиции можно посчитать.
protocol LibraryAudioPlayer: AnyObject {
    var currentTime: TimeInterval { get set }
    var duration: TimeInterval { get }
    var isPlaying: Bool { get }
    func play() -> Bool
    func pause()
    func stop()
}

extension AVAudioPlayer: LibraryAudioPlayer {}

@MainActor
final class Library: ObservableObject {
    @Published private(set) var items: [Item] = []
    @Published var selected: UUID? { didSet { if oldValue != selected { resetPlayer() } } }
    @Published private(set) var account: CloudAccount?
    @Published private(set) var recordingSince: Date?
    private var recordingOwner: String?
    @Published private(set) var recordingStoppedAt: Date?
    @Published private(set) var recordingSavePercent: Int?
    @Published private(set) var captureBusy = false
    @Published private(set) var levels = MeterReading()
    @Published private(set) var playing = false
    @Published private(set) var position = 0.0
    @Published private(set) var modelsReady = false
    @Published private(set) var working: [UUID: String] = [:]
    @Published private var exchangingLibrary = false
    @Published private(set) var cloudErrors: [UUID: String] = [:]
    @Published private var cloudRequests = CloudTranscriptions()
    // Sign-out and bulk updates replace account data used by in-flight jobs.
    // Other cloud requests only touch their own row and can run together.
    var syncBusy: Bool { exchangingLibrary || cloudRequests.hasActiveRequests }
    var canStartCloud: Bool { !exchangingLibrary && !authBusy }
    @Published private(set) var authBusy = false
    @Published private(set) var installingModels = false
    @Published private(set) var modelSetupProgress: ModelSetupProgress?
    @Published var notice: String? { didSet { undoRemoval = nil } }
    @Published private(set) var undoRemoval: UUID?
    @Published var failure: String?
    @Published var showRecordingSetup = false
    @Published var recordingAccessIssue: RecordingAccessError?
    @Published var theme = AudioTheme(rawValue: UserDefaults.standard.string(forKey: "audioTheme") ?? "") ?? .system {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: "audioTheme") }
    }
    @Published var textScale = AudioTextScale(rawValue: UserDefaults.standard.string(forKey: "audioTextScale") ?? "") ?? .standard {
        didSet { UserDefaults.standard.set(textScale.rawValue, forKey: "audioTextScale") }
    }
    @Published var audioRetention = AudioRetention(rawValue: UserDefaults.standard.integer(forKey: "audioRetentionDays")) ?? .never {
        didSet {
            UserDefaults.standard.set(audioRetention.rawValue, forKey: "audioRetentionDays")
            applyAudioRetention(audioRetention)
        }
    }
    @Published private var automaticSyncOwners = Set(UserDefaults.standard.stringArray(forKey: "automaticSyncOwners") ?? [])
    @Published var distinguishSpeakers = UserDefaults.standard.object(forKey: "distinguishSpeakers") as? Bool ?? true {
        didSet { UserDefaults.standard.set(distinguishSpeakers, forKey: "distinguishSpeakers") }
    }
    @Published var detectionEnabled = UserDefaults.standard.object(forKey: "detectMeetings") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(detectionEnabled, forKey: "detectMeetings")
            detector.setEnabled(detectionEnabled)
        }
    }

    struct CabinetRemoval {
        let accountID: String
        let jobID: String
    }

    private let root: URL
    private var cursors = LibraryCursors()
    let cloud = Cloud()
    let dictionary = DictionarySync()
    private let detector = MeetingDetector()
    private var recorder: Recorder?
    private let makePlayer: (URL) throws -> any LibraryAudioPlayer
    private var player: (any LibraryAudioPlayer)?
    // nil вне жеста. false означает, что до перемотки звук не играл,
    // в том числе если аудиофайл ещё ни разу не открывали.
    private var resumeAfterScrub: Bool?
    private var playerTimer: Timer?
    private var libraryVisible = false
    private var automaticSyncTask: Task<Void, Never>?
    private var retentionTask: Task<Void, Never>?
    var onRecording: ((Bool) -> Void)?
    var onMeeting: ((String) -> Void)?
    var onDismissMeeting: (() -> Void)?

    init(libraryRoot: URL? = nil, restoreAccount: Bool = true,
         makePlayer: @escaping (URL) throws -> any LibraryAudioPlayer = { file in
             let player = try AVAudioPlayer(contentsOf: file)
             player.prepareToPlay()
             return player
         }) {
        self.makePlayer = makePlayer
        root = libraryRoot ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Audio2TXT", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let library = root.appendingPathComponent("library.json")
            if FileManager.default.fileExists(atPath: library.path) {
                items = try JSONDecoder().decode([Item].self, from: Data(contentsOf: library))
                cursors.load(in: root)
            }
        } catch { failure = "Не удалось открыть библиотеку. \(error.localizedDescription)" }
        if restoreAccount {
            account = cloud.restore()
            selectPreferences(account?.accountId)
            cloud.selectDictionary(dictionary, account: account, legacy: .legacy)
        }
        // A crash between persisting an explicit permanent-removal request
        // and unlinking its files should resume that exact deletion.
        for item in items where item.eraseRequested == true {
            report { try finishErasing(item.id) }
        }
        modelsReady = FileManager.default.fileExists(atPath: models.appendingPathComponent(Offline.modelMarker).path)
        selected = visibleItems.first?.id
        detector.onMeeting = { [weak self] name in self?.onMeeting?(name) }
        detector.onDismissMeeting = { [weak self] in self?.onDismissMeeting?() }
        detector.setEnabled(detectionEnabled)
    }

    var visibleItems: [Item] {
        scopedItems.filter { $0.trashedAt == nil }
    }

    var recentlyRemoved: [Item] {
        scopedItems.filter { $0.trashedAt != nil && $0.eraseRequested != true && $0.erasedAt == nil }
            .sorted { ($0.trashedAt ?? .distantPast) > ($1.trashedAt ?? .distantPast) }
    }

    private var scopedItems: [Item] {
        items.filter { $0.accountScope == nil || account == nil || $0.accountScope == account?.accountId }
    }
    func cabinetText(for item: Item) -> Transcript? {
        // Keep each account's downloaded text separate from the local original.
        guard let owner = account?.accountId ?? item.accountScope else { return nil }
        let version = item.detachedCabinetVersions?[owner] ?? item.links[owner]?.documentVersion ?? item.links[owner]?.version
        return item.cabinetTexts[owner]?.withCabinetVersion(version)
    }

    var activeItem: Item? { visibleItems.first { $0.id == selected } }
    func pending(automatic: Bool = false) -> [Item] {
        guard let owner = account?.accountId else { return [] }
        return visibleItems.filter { $0.includedInSync(for: owner, automatic: automatic) }
    }

    func usesSharedTrash(_ item: Item) -> Bool {
        guard automaticSyncEnabled, let owner = account?.accountId else { return false }
        return item.links[owner] != nil || item.includedInSync(for: owner, automatic: true)
    }
    var isRecording: Bool { recordingSince != nil }
    var canQuit: Bool { !captureBusy && !isRecording }

    func recordingElapsed(at now: Date) -> TimeInterval {
        guard let recordingSince else { return 0 }
        return (recordingStoppedAt ?? now).timeIntervalSince(recordingSince)
    }
    var models: URL { root.appendingPathComponent("Models-v1", isDirectory: true) }

    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func audio(_ item: Item) -> URL? { item.audioFile.map { folder(item.id).appendingPathComponent($0) } }

    func hasLocalAudio(_ item: Item) -> Bool { item.audioFile != nil }

    func revealAudio(_ item: Item) {
        guard let file = audio(item), FileManager.default.fileExists(atPath: file.path) else {
            failure = "Аудиофайл этой записи недоступен на Mac."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    func openRecordingsFolder() {
        if !NSWorkspace.shared.open(root) { failure = "Не удалось открыть папку записей." }
    }

    func startBackgroundMaintenance() {
        applyTrashRetention()
        applyAudioRetention(audioRetention)
        retentionTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(600)) } catch { return }
                guard let self else { return }
                self.applyTrashRetention()
                self.applyAudioRetention(self.audioRetention)
            }
        }
    }

    var automaticSyncEnabled: Bool {
        account.map { automaticSyncOwners.contains($0.accountId) } ?? false
    }

    func setAutomaticSync(_ enabled: Bool) {
        guard let owner = account?.accountId else { return }
        if enabled { automaticSyncOwners.insert(owner) }
        else { automaticSyncOwners.remove(owner) }
        UserDefaults.standard.set(automaticSyncOwners.sorted(), forKey: "automaticSyncOwners")
        restartAutomaticSync()
    }

    func setLibraryVisible(_ visible: Bool) {
        // Открытие окна и активация приложения часто приходят вместе.
        // Один переход к видимой библиотеке запускает один цикл обмена.
        guard visible != libraryVisible else { return }
        libraryVisible = visible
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
            if let link = row.links[owner] {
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
            try update(row.id) { row in
                row.acknowledge(edit, owner: owner)
                row.apply(saved, owner: owner)
            }
            if let local = edit.document, local != saved.document {
                failure = "В кабинете текст изменился. Обе версии доступны в записи."
            }
        }
    }

    private func restartAutomaticSync() {
        dictionary.setAutomatic(automaticSyncEnabled && libraryVisible)
        let previous = automaticSyncTask
        previous?.cancel()
        guard libraryVisible, let id = account?.accountId, automaticSyncEnabled else { return }
        automaticSyncTask = Task { [weak self] in
            // После быстрого ухода в фон и возврата ждём освобождения
            // syncBusy отменённым запросом, иначе пропустим первый опрос.
            await previous?.value
            while !Task.isCancelled {
                guard let self, self.account?.accountId == id, self.automaticSyncEnabled else { return }
                await self.synchronize(automatic: true)
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
            }
        }
    }

    func applyAudioRetention(_ policy: AudioRetention, now: Date = Date()) {
        for item in items where item.audioCleanup != nil { report { try finishAudioCleanup(item.id) } }
        guard policy != .never else { return }
        let candidates = items.filter { item in
            let hasText = item.localText?.cues.isEmpty == false || item.cabinetTexts.values.contains { !$0.cues.isEmpty }
            return item.trashedAt == nil && item.accountScope == nil && item.audioFile != nil &&
            item.audioFile != "cabinet.mp3" && hasText &&
            working[item.id] == nil && item.cloudJobs.isEmpty &&
            !(selected == item.id && (playing || resumeAfterScrub != nil))
        }
        for item in candidates {
            guard let saved = item.transcriptionSavedAt else {
                // Older libraries don't contain a completion timestamp. Start
                // their retention window now so enabling it cannot purge them
                // immediately based on when recording originally began.
                report { try update(item.id) { $0.transcriptionSavedAt = now } }
                continue
            }
            guard policy.hasElapsed(since: saved, now: now), let name = item.audioFile else { continue }
            report {
                if selected == item.id { resetPlayer() }
                let files = name == "mix.m4a" ? [name, "microphone.caf", "system.caf"] : [name]
                try update(item.id) {
                    $0.audioCleanup = files
                    $0.audioFile = nil
                }
                try finishAudioCleanup(item.id)
            }
        }
    }

    private func finishAudioCleanup(_ id: UUID) throws {
        guard let files = items.first(where: { $0.id == id })?.audioCleanup else { return }
        let directory = folder(id)
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        guard directory.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent().path == resolvedRoot.path,
              files.allSatisfy({ URL(fileURLWithPath: $0).lastPathComponent == $0 && $0 != ".." }) else {
            throw AppError.message("Не удалось удалить просроченное аудио из папки записи.")
        }
        for file in files {
            let target = directory.appendingPathComponent(file)
            do { try FileManager.default.removeItem(at: target) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
        }
        try update(id) { $0.audioCleanup = nil }
    }

    private func transaction(_ edit: (inout [Item]) -> Void) throws {
        var next = items
        edit(&next)
        next.sort { $0.created > $1.created }
        // Persist the entire transaction before showing the new state. A failed
        // write leaves the previous index usable and never clears a recording.
        try JSONEncoder().encode(next).write(to: root.appendingPathComponent("library.json"), options: .atomic)
        items = next
    }

    private func update(_ id: UUID, _ edit: (inout Item) -> Void) throws {
        try transaction { items in
            guard let index = items.firstIndex(where: { $0.id == id }) else { return }
            edit(&items[index])
        }
    }

    func rename(_ item: Item, title: String) {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        report {
            try update(item.id) {
                $0.title = String(text.prefix(160))
                $0.followsCabinetTitle = false
                if let owner = account?.accountId, $0.links[owner] != nil || $0.unconfirmedUploadOwner == owner {
                    let title = $0.title
                    $0.enqueue(owner) { $0.title = title }
                }
            }
        }
    }

    func canRemoveFromMac(_ item: Item) -> Bool {
        // Moving an entry to the local trash does not need the cabinet.
        // Keep only this recording available until its own operation settles.
        working[item.id] == nil && item.cloudJobs.isEmpty
    }

    func canRemoveFromCabinet(_ item: Item) -> Bool {
        !syncBusy && canRemoveFromMac(item)
    }

    func cabinetRemoval(for item: Item) -> CabinetRemoval? {
        guard let owner = account?.accountId, let link = item.links[owner] else { return nil }
        return CabinetRemoval(accountID: owner, jobID: link.id)
    }

    func removeFromMac(_ id: UUID) {
        guard let item = visibleItems.first(where: { $0.id == id }), canRemoveFromMac(item) else { return }
        report {
            let date = Date()
            try update(id) {
                $0.moveToTrash(at: date)
                if usesSharedTrash($0), let owner = account?.accountId {
                    $0.sharedTrashOwner = owner
                    $0.enqueue(owner) { $0.trash = .move(date) }
                }
            }
            selectAfterRemoving(id)
            notice = "Запись в «Недавно удалённых» на \(Item.trashDays) дней"
            undoRemoval = id
        }
    }

    func removeFromCabinet(_ id: UUID, target: CabinetRemoval, includeMac: Bool) async {
        // Bind the dialog to the exact account and result that the user saw.
        guard let current = account, current.accountId == target.accountID,
              let item = visibleItems.first(where: { $0.id == id }), canRemoveFromCabinet(item),
              item.links[current.accountId]?.id == target.jobID else {
            failure = "Запись или аккаунт изменились. Откройте меню записи заново."
            return
        }
        exchangingLibrary = true
        working[id] = "Удаляем из кабинета…"
        defer { exchangingLibrary = false; working[id] = nil }
        do {
            try await cloud.remove(target.jobID, account: current)
        } catch {
            failure = "Кабинет не подтвердил удаление. Запись на Mac сохранена. \(error.localizedDescription)"
            return
        }
        do {
            try update(id) { recording in
                Self.detachCabinetCopy(&recording, owner: current.accountId)
                // Apply the reversible Mac step only after the server confirms.
                if includeMac { recording.moveToTrash(at: Date()) }
            }
            if includeMac {
                selectAfterRemoving(id)
                notice = "Из кабинета удалено. На Mac — в «Недавно удалённых»."
                undoRemoval = id
            } else {
                notice = "Запись удалена из кабинета"
            }
        } catch {
            failure = "В кабинете запись удалена. Не удалось обновить библиотеку Mac. \(error.localizedDescription)"
        }
    }

    private static func detachCabinetCopy(_ item: inout Item, owner: String) {
        // Keep the local text and the already downloaded cabinet version in
        // their original account boundaries. Bulk upload must not send the
        // local text back unless the user chooses the individual action.
        if let link = item.links.removeValue(forKey: owner), link.version > 0 {
            var versions = item.detachedCabinetVersions ?? [:]
            versions[owner] = link.documentVersion ?? link.version
            item.detachedCabinetVersions = versions
        }
        item.pendingEdits?[owner] = nil
        if item.sharedTrashOwner == owner { item.sharedTrashOwner = nil }
        item.removedCabinetOwners = (item.removedCabinetOwners ?? []).union([owner])
    }

    private func selectAfterRemoving(_ id: UUID) {
        if selected == id { selected = visibleItems.first?.id }
    }

    func restoreRecording(_ id: UUID) {
        guard let item = recentlyRemoved.first(where: { $0.id == id }), !syncBusy else { return }
        let now = Date()
        // The user can reach Undo just after the deadline and before the next
        // maintenance pass. Resolve the deadline before restoring the item.
        if item.sharedTrashOwner == nil, let expires = item.trashExpiresAt, expires <= now {
            applyTrashRetention(now: now)
            return
        }
        report {
            // Обновления пропускались, пока запись была в корзине.
            for owner in item.links.keys where item.sharedTrashOwner != owner {
                try cursors.commit(nil, for: owner, in: root)
            }
            try update(id) {
                if automaticSyncEnabled, let owner = account?.accountId, $0.sharedTrashOwner == owner {
                    $0.enqueue(owner) { $0.trash = .restore }
                }
                $0.trashedAt = nil
                $0.trashExpiresAt = nil
            }
            selected = id
            notice = "Запись восстановлена на Mac"
        }
    }

    func eraseRecording(_ id: UUID) {
        guard recentlyRemoved.contains(where: { $0.id == id }), !syncBusy else { return }
        report {
            try eraseLocalCopy(id)
            notice = "Запись удалена с Mac навсегда"
        }
    }

    func applyTrashRetention(now: Date = Date()) {
        // Keep disk changes out of a cabinet sync that has suspended while
        // holding the previous library entry. The next pass retries cleanup.
        guard !syncBusy else { return }
        report {
            let legacy = items.filter {
                $0.trashedAt != nil && $0.trashExpiresAt == nil && $0.erasedAt == nil && $0.eraseRequested != true
            }
            if !legacy.isEmpty {
                // Commit the grace deadline once. Restarting cannot extend it,
                // and an unsuccessful write cannot delete a legacy entry.
                let ids = Set(legacy.map(\.id))
                let expires = now.addingTimeInterval(Item.trashLifetime)
                try transaction { records in
                    for i in records.indices where ids.contains(records[i].id) {
                        records[i].trashExpiresAt = expires
                    }
                }
            }
        }
        // The server may have restored this item while the device was
        // offline. Only a confirmed purge releases the local copy for expiry.
        for item in items where item.trashedAt != nil && item.erasedAt == nil {
            if item.eraseRequested == true {
                report { try finishErasing(item.id) }
            } else if item.sharedTrashOwner == nil, let expires = item.trashExpiresAt, expires <= now {
                report { try eraseLocalCopy(item.id) }
            }
        }
    }

    private func eraseLocalCopy(_ id: UUID) throws {
        // Persist the intent before touching audio. A failed disk write leaves
        // its files recoverable. A later pass resumes the same local deletion.
        try update(id) { $0.eraseRequested = true }
        if undoRemoval == id { undoRemoval = nil }
        try finishErasing(id)
    }

    private func finishErasing(_ id: UUID) throws {
        let directory = folder(id)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        try transaction { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else { return }
            let original = records[index]
            if original.links.isEmpty {
                records.remove(at: index)
            } else {
                // Keep only the IDs needed to block an automatic reimport.
                records[index] = Item(id: id, title: "", created: original.created, duration: 0,
                                      links: original.links, trashedAt: original.trashedAt, erasedAt: Date())
            }
        }
    }

    func saveTranscript(_ transcript: TranscriptExport, as format: ExportFormat) async {
        let panel = NSSavePanel()
        panel.title = "Сохранить расшифровку"
        panel.nameFieldStringValue = "\(transcript.fileName).\(format.rawValue)"
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .data]
        guard await panel.begin() == .OK, let target = panel.url else { return }
        do {
            // Export long documents off the main actor and atomically replace
            // the file so a failed write cannot truncate a previous export.
            try await Task.detached(priority: .userInitiated) {
                try transcript.data(for: format).write(to: target, options: .atomic)
            }.value
            notice = "Расшифровка сохранена"
        } catch { failure = "Не удалось сохранить расшифровку. \(error.localizedDescription)" }
    }

    func copyTranscript(_ transcript: TranscriptExport) {
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        if clipboard.setString(transcript.plainText, forType: .string) {
            notice = "Расшифровка скопирована"
        } else {
            failure = "Не удалось скопировать расшифровку."
        }
    }

    func copyTranscriptPath(_ transcript: TranscriptExport, for id: UUID,
                            clipboard: NSPasteboard = .general) {
        do {
            // Cabinet-only entries may not have a directory yet. Keep one
            // stable TXT per recording, even after a rename or a change of
            // export settings, so previously copied paths still work.
            let directory = folder(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent("Расшифровка.txt")
            try transcript.data(for: .txt).write(to: target, options: .atomic)

            // Publish the absolute path only after the new TXT is on disk.
            // If writing fails, keep the user's old clipboard contents.
            clipboard.clearContents()
            if clipboard.setString(target.path, forType: .string) {
                notice = "Путь к TXT-файлу скопирован"
            } else {
                failure = "Не удалось скопировать путь к TXT-файлу."
            }
        } catch { failure = "Не удалось сохранить TXT-файл. \(error.localizedDescription)" }
    }

    func skipMeetingSuggestion() { detector.dismissSuggestion() }

    func startRecording() async {
        guard recorder == nil, !captureBusy else { return }
        // Keep microphone onboarding explicit. Only the actual system audio
        // request can tell if ScreenCaptureKit will accept this process.
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            showRecordingSetup = true
            return
        }
        captureBusy = true
        detector.isRecording = true
        defer { captureBusy = false }
        let id = UUID()
        let directory = folder(id)
        let owner = account?.accountId
        let capture = Recorder(directory: directory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            capture.onLevels = { [weak self, weak capture] levels in
                Task { @MainActor in
                    guard let self, self.recorder === capture, self.recordingStoppedAt == nil else { return }
                    self.levels = levels
                }
            }
            capture.onFailure = { [weak self, weak capture] error in
                Task { @MainActor in
                    guard let self, self.recorder === capture, !self.captureBusy else { return }
                    await self.stopRecording()
                    self.failure = "Запись прервана. \(error.localizedDescription)"
                }
            }
            try await capture.start()
            recordingAccessIssue = nil
            recorder = capture
            recordingOwner = owner
            recordingSince = Date()
            onRecording?(true)
        } catch {
            detector.isRecording = false
            // A failed permission request creates an empty folder. If macOS
            // already delivered a track, keep the written bytes for recovery.
            if (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.isEmpty == true {
                try? FileManager.default.removeItem(at: directory)
            }
            if let accessError = error as? RecordingAccessError {
                recordingAccessIssue = accessError
                showRecordingSetup = true
            } else {
                failure = error.localizedDescription
            }
        }
    }

    func stopRecording() async {
        guard let capture = recorder, !captureBusy, let started = recordingSince else { return }
        // The stop click ends the recording timer. Closing and mixing the
        // tracks can continue for a while without extending that duration.
        recordingStoppedAt = .now
        recordingSavePercent = nil
        captureBusy = true
        defer {
            recorder = nil
            recordingOwner = nil
            recordingSince = nil
            recordingStoppedAt = nil
            recordingSavePercent = nil
            captureBusy = false
            levels = MeterReading()
            detector.isRecording = false
            onRecording?(false)
        }
        do {
            let result = try await capture.finish { [weak self, weak capture] percent in
                Task { @MainActor in
                    guard let self, self.recorder === capture, self.recordingStoppedAt != nil else { return }
                    self.recordingSavePercent = percent
                }
            }
            let id = UUID(uuidString: capture.directory.lastPathComponent)!
            let text = started.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(Locale(identifier: "ru")))
            let item = Item(id: id, title: "Запись на Mac · \(text)", created: started,
                            duration: result.duration, audioFile: "mix.m4a", sourceAccountID: recordingOwner)
            try transaction { $0.append(item) }
            selected = id
        } catch {
            failure = "Не удалось завершить запись. \(error.localizedDescription)\n\(capture.directory.path)"
        }
    }

    func importAudio() async {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let source = panel.url else { return }
        do {
            try await importAudio(from: source)
        } catch {
            failure = "Не удалось импортировать «\(source.lastPathComponent)». \(error.localizedDescription)"
        }
    }

    private func importAudio(from source: URL) async throws {
        let owner = account?.accountId
        let metadata = try await AudioImport.inspect(source)
        guard metadata.duration.isFinite, metadata.duration > 0 else {
            throw AppError.message("Не удалось прочитать длительность.")
        }
        let name = metadata.fileExtension.isEmpty ? "import" : "import." + metadata.fileExtension
        let id = UUID()
        let directory = folder(id)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try files.copyItem(at: source, to: directory.appendingPathComponent(name))
            let item = Item(id: id, title: source.deletingPathExtension().lastPathComponent,
                            duration: metadata.duration, audioFile: name, sourceAccountID: owner)
            try transaction { $0.append(item) }
            selected = id
        } catch {
            // This folder belongs to the failed import; without an index entry
            // nobody could reopen the partial copy or remove it from the UI.
            try? files.removeItem(at: directory)
            throw error
        }
    }

    func play(_ item: Item) {
        report {
            let player = try loadPlayer(item)
            if player.isPlaying {
                player.pause()
                playing = false
            } else {
                if player.currentTime >= player.duration - 0.02 { player.currentTime = 0 }
                playing = player.play()
                if !playing { throw AppError.message("Не удалось начать воспроизведение.") }
            }
        }
    }

    func editPlaybackPosition(_ item: Item, editing: Bool) {
        // При смене записи resetPlayer отменяет жест. Запоздалое отпускание
        // старого ползунка не должно открывать файл предыдущей записи.
        guard selected == item.id else { return }
        if editing {
            // Фактическое состояние может опережать обновление таймера на 100 мс.
            resumeAfterScrub = player?.isPlaying == true
            player?.pause()
            playing = false
        } else if let resume = resumeAfterScrub {
            resumeAfterScrub = nil
            seek(item, time: position, autoplay: resume)
        }
    }

    func setPlaybackPosition(_ item: Item, time: Double) {
        guard selected == item.id else { return }
        if resumeAfterScrub != nil {
            // Ползунок и подпись показывают будущую позицию. Пока тянем,
            // не передвигаем декодер и не проигрываем обрывки записи.
            position = time
        } else {
            // Дискретное изменение с клавиатуры не всегда открывает жест.
            seek(item, time: time)
        }
    }

    func seek(_ item: Item, time: Double, autoplay: Bool = false) {
        report {
            let player = try loadPlayer(item)
            player.currentTime = min(player.duration, max(0, time))
            position = player.currentTime
            if autoplay, !player.isPlaying { playing = player.play() }
        }
    }

    private func loadPlayer(_ item: Item) throws -> any LibraryAudioPlayer {
        if let player { return player }
        guard let file = audio(item) else { throw AppError.message("Для прослушивания скачайте аудио.") }
        let instance = try makePlayer(file)
        player = instance
        playerTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updatePlaybackClock() }
        }
        return instance
    }

    func updatePlaybackClock() {
        // Отложенное обновление не должно вернуть бегунок на место паузы.
        guard resumeAfterScrub == nil, let player else { return }
        position = player.currentTime
        playing = player.isPlaying
    }

    private func resetPlayer() {
        resumeAfterScrub = nil
        player?.stop()
        player = nil
        playerTimer?.invalidate()
        playerTimer = nil
        position = 0
        playing = false
    }

    func setupModels() async {
        guard !installingModels else { return }
        installingModels = true
        defer {
            modelSetupProgress = nil
            installingModels = false
        }
        do {
            try await Offline.setup(models: models) { [weak self] progress in
                self?.modelSetupProgress = progress
            }
            modelsReady = true
            notice = "Локальные модели готовы."
        } catch { failure = error.localizedDescription }
    }

    func transcribe(_ item: Item) async {
        guard let file = audio(item), working[item.id] == nil else { return }
        let speakers = distinguishSpeakers
        if !modelsReady { await setupModels() }
        guard modelsReady, working[item.id] == nil, visibleItems.contains(where: { $0.id == item.id }) else { return }
        working[item.id] = "Распознаём на Mac"
        defer { working[item.id] = nil }
        let result = folder(item.id).appendingPathComponent(".transcription-incomplete.json")
        do {
            let owner = account?.accountId
            let dictionary = self.dictionary.value
            let data: Data
            if let engine = Offline.portableEngine {
                // The system WebKit process owns the WASM modules. It reads
                // disk-backed audio from this job only, even with the UI closed.
                data = try await MacTranscriber.transcribe(file, models: models,
                    resources: engine, speakers: speakers, hotwords: dictionary.hotwords) { [weak self] stage, percent in
                    let message = "\(stage) · \(percent)%"
                    if self?.working[item.id] != message { self?.working[item.id] = message }
                }
            } else {
                // Keep the development build without portable assets usable.
                try await Offline.run(interpreter: models.appendingPathComponent("python/bin/python").path,
                                      mode: "recognize", models: models,
                                      arguments: [file.path, result.path] + (speakers ? [] : ["--no-speakers"]),
                                      hotwords: dictionary.hotwords)
                data = try Data(contentsOf: result)
            }
            let decoder = JSONDecoder()
            var text = try decoder.decode(Transcript.self, from: data)
            let canonicalDuration: Int?
            if Offline.usesPortableEngine {
                canonicalDuration = try decoder.decode(Offline.DecodedDuration.self, from: data).duration
            } else {
                canonicalDuration = nil
                // Older releases used playback metadata from AVFoundation.
                // Keep their existing bounds until the whole pipeline moves.
                text = Transcript(speakers: text.speakers, cues: text.cues.compactMap { cue in
                    let end = min(cue.end, item.durationMs)
                    return end > cue.start ? .init(start: cue.start, end: end, speaker: cue.speaker, text: cue.text) : nil
                })
            }
            // Only newly recognized local text needs this pass. Server
            // documents are final, including any manual edits.
            text = dictionary.apply(to: text, distinguishSpeakers: speakers)
            // The shared decoder checks timestamps against the decoded
            // frame count. Playback metadata may round an AAC tail differently.
            try update(item.id) {
                if let canonicalDuration { $0.duration = Double(canonicalDuration) / 1000 }
                $0.localText = text
                if let owner, let link = $0.links[owner] {
                    $0.enqueue(owner) {
                        $0.document = text
                        $0.baseDocumentVersion = link.documentVersion ?? link.version
                    }
                }
                $0.transcriptionSavedAt = Date()
            }
            try? FileManager.default.removeItem(at: result)
        } catch { failure = error.localizedDescription }
    }

    func signIn() {
        guard account == nil, !authBusy else { return }
        report { try cloud.beginSignIn() }
    }

    func handleSignInCallback(_ url: URL) async -> Bool {
        guard account == nil, !authBusy else { return false }
        authBusy = true
        defer { authBusy = false }
        do {
            guard let signedIn = try await cloud.finishSignIn(url) else { return false }
            account = signedIn
            cloud.selectDictionary(dictionary, account: account, legacy: .empty)
            selectPreferences(account?.accountId)
            restartAutomaticSync()
            if activeItem == nil { selected = visibleItems.first?.id }
            notice = "Вход выполнен."
            return true
        } catch {
            failure = error.localizedDescription
            return false
        }
    }

    func signOut() async {
        guard let current = account, !authBusy, !syncBusy else { return }
        authBusy = true
        defer { authBusy = false }
        do {
            try cloud.forget()
            cloudRequests = CloudTranscriptions()
            cloudErrors.removeAll()
            account = nil
            selectPreferences(nil)
            dictionary.select(nil)
            restartAutomaticSync()
            try await cloud.revoke(current)
        } catch { failure = error.localizedDescription }
    }

    func remote(_ item: Item) -> Item.Remote? {
        if let owner = account?.accountId { return item.links[owner] }
        return nil
    }

    func openCabinet() {
        NSWorkspace.shared.open(cloud.cabinet())
    }

    func openEditor(_ item: Item) {
        if let link = remote(item) { NSWorkspace.shared.open(cloud.editor(link.id)) }
    }

    func sendText(_ item: Item) async {
        guard let user = account, !syncBusy else { return }
        exchangingLibrary = true
        defer { exchangingLibrary = false }
        if await upload([item], to: user, showFeedback: true) { notice = "Текст отправлен в кабинет." }
    }

    // The toolbar and timer run the same exchange, even when there are no
    // pending uploads. A failed pull must not resurrect stale cabinet copies.
    func synchronize(automatic: Bool = false) async {
        guard let user = account, !syncBusy else { return }
        exchangingLibrary = true
        defer { exchangingLibrary = false }
        do {
            // Profile and library are independent. An old server without
            // preference routes should still be able to transfer transcripts.
            var profileOK = false
            do { profileOK = try await syncProfile(user, automatic: automatic) }
            catch { try Task.checkCancellation() }
            try await sendEdits(user)
            try await pull(user)
            try Task.checkCancellation()
            let success = await upload(pending(automatic: automatic), to: user, showFeedback: !automatic)
            if !automatic && success {
                notice = profileOK ? "Синхронизация завершена." : "Записи синхронизированы. Словарь или настройки не обновились."
            }
        } catch {
            if !automatic, !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func upload(_ list: [Item], to current: CloudAccount, showFeedback: Bool) async -> Bool {
        var issues = [String]()
        for queued in list {
            guard !Task.isCancelled else { break }
            // A previous upload can suspend the batch long enough for the user
            // to move a later entry to the trash. Resolve it again before sending.
            guard let item = visibleItems.first(where: { $0.id == queued.id }),
                  let text = item.localText, item.links[current.accountId] == nil else { continue }
            working[item.id] = "Загружаем текст"
            do {
                try update(item.id) { $0.beginUpload(owner: current.accountId) }
                let entry = try await cloud.saveText(id: item.id, title: item.title,
                    duration: item.durationMs, recordedAt: item.recordedAt, document: text, account: current)
                // Idempotent PUT may have returned a newer edited document.
                let result = try await cloud.document(entry.id, account: current)
                try update(item.id) {
                    if $0.title != item.title {
                        let title = $0.title
                        $0.enqueue(current.accountId) { $0.title = title }
                    }
                    $0.apply(result, owner: current.accountId)
                }
            } catch {
                issues.append("\(item.title) — \(error.localizedDescription)")
            }
            working[item.id] = nil
        }
        if showFeedback && !issues.isEmpty { failure = issues.joined(separator: "\n") }
        return issues.isEmpty && !Task.isCancelled
    }

    private func pull(_ current: CloudAccount) async throws {
        let owner = current.accountId
        let linked = Set(items.compactMap { $0.links[owner]?.id })
        let changes = try await cloud.changes(account: current, cursor: cursors[owner])
        let removed = changes.removals(from: linked)
        var byID = [UUID: Item]()
        var byRemote = [String: UUID]()
        for item in items {
            byID[item.id] = item
            if let id = item.links[owner]?.id { byRemote[id] = item.id }
            if let job = item.cloudJobs[owner] { byRemote[job] = item.id }
        }
        var metadata = [UUID: CloudEntry]()
        var documents = [(UUID?, CloudDocument)]()
        for var entry in changes.entries.values {
            try Task.checkCancellation()
            let match = (byRemote[entry.id] ?? entry.localId).flatMap { byID[$0] }
            if let match, match.trashedAt != nil,
               match.sharedTrashOwner != owner || match.erasedAt != nil { continue }
            if let date = match?.missingDate(for: entry) {
                entry = try await cloud.setRecordedAt(date, for: entry.id, account: current)
            }
            if let match, let link = match.links[owner], link.id == entry.id, link.version == entry.version {
                if match.needsMetadata(entry, owner: owner) { metadata[match.id] = entry }
            } else {
                let result = try await cloud.document(entry.id, account: current)
                documents.append((match?.id, result))
            }
        }
        // Повторная отправка с тем же localId после потери ответа
        // может вернуть существующий текст, уже позади курсора.
        for item in items where item.trashedAt == nil {
            guard let link = item.links[owner], link.version < 0,
                  changes.entries[link.id] == nil, !removed.contains(link.id) else { continue }
            try Task.checkCancellation()
            let result = try await cloud.document(link.id, account: current)
            documents.append((item.id, result))
        }
        try Task.checkCancellation()
        try applyChanges(owner: owner, metadata: metadata, documents: documents, removed: removed)
        try cursors.commit(changes.nextCursor, for: owner, in: root)
        if activeItem == nil { selected = visibleItems.first?.id }
    }

    func applyChanges(owner: String, metadata: [UUID: CloudEntry],
                      documents: [(UUID?, CloudDocument)], removed: Set<String>) throws {
        // Обновляем текущие записи по UUID, сохраняя локальные правки,
        // сделанные во время сети. Одна сортировка и запись на весь пакет.
        if !metadata.isEmpty || !documents.isEmpty || !removed.isEmpty {
            try transaction { records in
                var indices = [UUID: Int]()
                for i in records.indices {
                    let id = records[i].id
                    indices[id] = i
                    if let link = records[i].links[owner], removed.contains(link.id) {
                        Self.detachCabinetCopy(&records[i], owner: owner)
                    } else if let entry = metadata[id] {
                        records[i].applyMetadata(entry, owner: owner)
                    }
                }
                for (id, result) in documents {
                    if let id, let i = indices[id] {
                        records[i].apply(result, owner: owner)
                    } else if id == nil {
                        records.append(Self.imported(result, owner: owner))
                    }
                }
            }
        }
    }

    private static func imported(_ result: CloudDocument, owner: String) -> Item {
        let entry = result.entry
        var item = Item(title: entry.title, created: Date(timeIntervalSince1970: entry.recordedAt ?? entry.created),
                        duration: Double(entry.duration) / 1000, accountScope: owner, followsCabinetTitle: true)
        item.apply(result, owner: owner)
        return item
    }

    func download(_ item: Item) async {
        guard let current = account, let link = remote(item), !syncBusy else { return }
        exchangingLibrary = true
        working[item.id] = "Скачиваем аудио"
        defer { exchangingLibrary = false; working[item.id] = nil }
        do {
            let temp = try await cloud.download(link.id, account: current)
            defer { try? FileManager.default.removeItem(at: temp) }
            let directory = folder(item.id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent("cabinet.mp3")
            if FileManager.default.fileExists(atPath: target.path) {
                _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
            } else { try FileManager.default.moveItem(at: temp, to: target) }
            try update(item.id) { $0.audioFile = target.lastPathComponent }
        } catch { failure = error.localizedDescription }
    }

    func hasCloudJob(_ item: Item) -> Bool {
        guard let owner = account?.accountId else { return false }
        return item.cloudJobs[owner] != nil
    }

    func quote(for item: Item) -> CloudTranscriptions.Quote? {
        guard let owner = account?.accountId, let quote = cloudRequests.quotes[item.id],
              item.cloudJobs[owner] == quote.job else { return nil }
        return quote
    }

    func postpone(_ quote: CloudTranscriptions.Quote) {
        // Only dismiss the price. The persisted job allows a later status
        // refresh without uploading the audio a second time.
        cloudRequests.dismiss(quote)
    }

    func cloudTranscribe(_ selection: Item, confirmed: CloudTranscriptions.Quote? = nil) async {
        guard let current = account, canStartCloud,
              let item = visibleItems.first(where: { $0.id == selection.id }),
              let file = audio(item), working[item.id] == nil,
              cloudRequests.begin(item.id, job: item.cloudJobs[current.accountId], confirmed: confirmed) else { return }
        let speakers = distinguishSpeakers
        cloudErrors[item.id] = nil
        working[item.id] = confirmed == nil ? "Проверяем статус" : "Запускаем расшифровку"
        defer {
            working[item.id] = nil
            cloudRequests.finish(item.id)
        }
        do {
            let job: String
            if let prior = item.cloudJobs[current.accountId] {
                job = prior
                if let confirmed {
                    try await cloud.start(job, account: current, dictionary: confirmed.dictionary)
                }
            } else {
                working[item.id] = "Готовим звук"
                job = try await AudioImport.withUploadAudio(from: file) { audio in
                    working[item.id] = "Отправляем звук"
                    return try await cloud.upload(audio, title: item.title, recordedAt: item.recordedAt,
                                                  distinguishSpeakers: speakers, account: current) { [weak self] fraction in
                        self?.working[item.id] = "Отправляем звук · \(Int(fraction * 100))%"
                    }
                }
                try update(item.id) { $0.cloudJobs[current.accountId] = job }
            }
            // Persist the job before polling. Reopening or another click resumes
            // status instead of sending the file again or creating a second charge.
            for _ in 0..<90 {
                let status = try await cloud.job(job, account: current)
                switch status.state {
                case "done":
                    let result = try await cloud.document(job, account: current)
                    try update(item.id) { $0.apply(result, owner: current.accountId) }
                    notice = "«\(item.title)» — облачная расшифровка готова."
                    return
                case "priced":
                    guard let price = status.priceKopecks else {
                        throw AppError.message("Не удалось получить стоимость. Обновите статус записи.")
                    }
                    cloudRequests.offer(.init(id: item.id, job: job, price: price, dictionary: dictionary.value))
                    return
                case "failed", "cancelled":
                    try update(item.id) { $0.cloudJobs.removeValue(forKey: current.accountId) }
                    throw AppError.message(status.message)
                default:
                    working[item.id] = status.message
                    try await Task.sleep(for: .seconds(4))
                }
            }
            notice = "«\(item.title)» ещё обрабатывается. Обновите статус из библиотеки."
        } catch {
            if let error = error as? HTTPFailure, error.status == 404, item.cloudJobs[current.accountId] != nil {
                report { try update(item.id) { $0.cloudJobs.removeValue(forKey: current.accountId) } }
            }
            // The global failure handler brings the library to the front.
            // A background response must not interrupt another confirmation.
            cloudErrors[item.id] = error.localizedDescription
        }
    }

    private func report(_ operation: () throws -> Void) {
        do { try operation() } catch { failure = error.localizedDescription }
    }
}

struct ModelSetupProgress: Decodable, Sendable {
    let completed: Int
    let total: Int
    let fileName: String?
    let receivedBytes: Int64?

    static let linePrefix = "audio2txt-models "
}

enum Offline {
    static let portableEngine: URL? = Bundle.main.resourceURL.flatMap { root in
        let engine = root.appending(path: "portable-engine", directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: engine.appending(path: "index.html").path) ? engine : nil
    }

    static var usesPortableEngine: Bool { portableEngine != nil }

    // A previous installation can have the native v2 marker before the
    // exact ONNX diarization files needed by this build are available.
    static var modelMarker: String { usesPortableEngine ? "ready-portable-overlap-v2" : "ready-v2" }

    struct DecodedDuration: Decodable {
        let duration: Int

        enum CodingKeys: String, CodingKey {
            case duration = "duration_ms"
        }
    }

    static func setup(models: URL, onProgress: @escaping @MainActor @Sendable (ModelSetupProgress) -> Void) async throws {
        guard let setup = Bundle.main.url(forResource: "setup-models", withExtension: "sh"),
              let uv = Bundle.main.url(forAuxiliaryExecutable: "uv"),
              let script = Bundle.main.url(forResource: "offline", withExtension: "py") else {
            throw AppError.message("В сборке отсутствует установщик локальных моделей.")
        }
        try await launch("/bin/bash", [setup.path, uv.path, script.path, models.path], onProgress: onProgress)
    }

    static func run(interpreter: String, mode: String, models: URL, arguments: [String],
                    hotwords: String) async throws {
        guard let script = Bundle.main.url(forResource: "offline", withExtension: "py") else {
            throw AppError.message("В сборке отсутствует локальный движок.")
        }
        // The development Python engine consumes the same plain hint file.
        // Never put personal terms on the process command line.
        var command = ["-I", script.path, mode, models.path] + arguments
        if hotwords.isEmpty { return try await launch(interpreter, command) }
        let hints = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try (hotwords + "\n").write(to: hints, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: hints) }
        command += ["--hotwords-file", hints.path]
        try await launch(interpreter, command)
    }

    private static func launch(_ executable: String, _ arguments: [String],
                               onProgress: (@MainActor @Sendable (ModelSetupProgress) -> Void)? = nil) async throws {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = onProgress == nil ? FileHandle.nullDevice : pipe
            process.standardError = pipe
            try process.run()
            // Drain while the child runs, off the main actor. Setup writes
            // newline-delimited progress and diagnostics to the same pipe.
            // A read may split one record, so keep its tail for the next chunk.
            let reader = pipe.fileHandleForReading
            var pending = Data()
            var diagnostic: String?
            let decoder = JSONDecoder()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[..<newline], as: UTF8.self)
                    pending.removeSubrange(...newline)
                    if let onProgress, line.hasPrefix(ModelSetupProgress.linePrefix),
                       let progress = try? decoder.decode(ModelSetupProgress.self,
                           from: Data(line.dropFirst(ModelSetupProgress.linePrefix.count).utf8)) {
                        await onProgress(progress)
                    } else if !line.isEmpty {
                        diagnostic = line
                    }
                }
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                if !pending.isEmpty { diagnostic = String(decoding: pending, as: UTF8.self) }
                throw AppError.message(diagnostic ?? "Локальный движок завершился с ошибкой.")
            }
        }.value
    }
}
