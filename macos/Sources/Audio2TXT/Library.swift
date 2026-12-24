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
    var localEdited: Bool?
    var histories: [String: TranscriptHistory]?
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
    var recordingSource: String?
    var links: [String: Remote] = [:]
    var cloudJobs: [String: String] = [:]
    var cloudStarts: [String: CloudStartIntent]?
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
        var hasTranscript: Bool? = nil
        // Длительность карточки известна до распознавания и может отличаться
        // от длины декодированного AAC на устройстве. Старый индекс её не хранит.
        var durationMs: Int? = nil
    }

    var durationMs: Int { Int((duration * 1000).rounded()) }

    // Bulk transfers must never move a local copy from one account to
    // another. Legacy unbound files can still be sent by a manual sync.
    func includedInSync(for owner: String, automatic: Bool, includeRecordings: Bool = false) -> Bool {
        guard accountScope == nil, (localText != nil || (includeRecordings && audioFile != nil)),
              links[owner] == nil, cloudJobs[owner] == nil,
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
        return newDate || links[owner]?.audio != entry.audio || links[owner]?.durationMs != entry.duration
            || (followsCabinetTitle == true && accountScope == owner && title != entry.title)
    }

    mutating func applyMetadata(_ entry: CloudEntry, owner: String) {
        if followsCabinetTitle == true && accountScope == owner { title = entry.title }
        applyRecordedAt(entry)
        links[owner]?.audio = entry.audio
        links[owner]?.durationMs = entry.duration
        recordingSource = entry.recordingSource ?? recordingSource
        reconcileMetadata(entry, owner: owner)
    }

    // 1.6.2 могла принять новую машинную разбивку за конкурирующую
    // правку и сама пометить старую как manual. В отличие от writeText,
    // в этом случае нет оригинала, сохранённого перед первым вводом.
    // Требуем точного воспроизведения ОБЕИХ версий из исходных фрагментов,
    // включая время, границы, метки и имена. Сравнения слов недостаточно.
    mutating func resolveMachineGrouping(_ owner: String) {
        var h = history(owner)
        guard h.conflict == true, h.disputed == nil, h.original == nil,
              links[owner]?.documentVersion == 0, localEdited != true, let raw = localText,
              let edit = pendingEdits?[owner], edit.baseDocumentVersion == 0,
              let queued = edit.document, let remote = cachedDocument(owner)?.editable,
              queued.matches(Transcript(speakers: raw.speakers, cues: raw.joinedCues(legacyGrouping: true)))
        else { return }
        // Версия 0 могла быть кэширована до нового правила для начала
        // фразы. Обе машинные версии воспроизводим с полным сравнением.
        let previous = Transcript(speakers: raw.speakers,
                                  cues: raw.joinedCues(legacyGrouping: false, repairLeadingWords: false))
        guard raw.editable.submitted.matches(remote) || previous.submitted.matches(remote) else { return }

        // Оставляем исходные фрагменты и ответ кабинета. Убираем только документ
        // из очереди, чтобы не отправить старую разбивку как ручную правку.
        clearTextEdit(owner)
        h.conflict = nil
        putHistory(h, owner)
    }

    mutating func apply(_ result: CloudDocument, owner: String, sent: Transcript? = nil) {
        let entry = result.entry
        // Сверяем ответ с текущим черновиком в тех же границах, что и
        // отправка. Сервер объединяет машинные фрагменты. После потери
        // ответа этот же документ может прийти через обычное чтение.
        // Не подменяем текст, если пользователь уже продолжил редактирование.
        if let received = result.document, let pending = pendingEdits?[owner],
           let draft = pending.document, draft.cues.contains(where: { $0.end > entry.duration }) {
            let fitted = draft.fittingCard(entry.duration)
            let expected = fitted.withCabinetVersion(pending.manual == true ? 1 : 0).editable.submitted
            if received.withCabinetVersion(entry.documentVersion ?? entry.version).editable.matches(expected) {
                pendingEdits?[owner]?.document = fitted
            }
        }
        // Reconcile before replacing the last common snapshot. After this
        // point cabinetTexts is the new base for a future local edit.
        reconcileTranscript(result, owner: owner, sent: sent)
        // У оригинала остаётся локальное имя, у копии — название из кабинета.
        if followsCabinetTitle == true && accountScope == owner { title = entry.title }
        applyRecordedAt(entry)
        if audioFile == nil { duration = Double(entry.duration) / 1000 }
        reconcileMetadata(entry, owner: owner)
        links[owner] = Remote(id: entry.id, version: entry.version, audio: entry.audio,
                              documentVersion: entry.documentVersion, hasTranscript: entry.hasTranscript,
                              durationMs: entry.duration)
        recordingSource = entry.recordingSource ?? recordingSource
        cabinetTexts[owner] = result.document
        detachedCabinetVersions?.removeValue(forKey: owner)
        resolveMachineGrouping(owner)
        removedCabinetOwners?.remove(owner)
        // Sync can return an earlier transcript while a new job is pending.
        // Only the matching result retires that job.
        if let job = cloudJobs[owner], job == entry.id || job == entry.transcriptionJobId || result.preview != nil {
            transcriptionSavedAt = Date()
            clearCloudJob(for: owner)
        }
    }

    func cloudStart(for owner: String) -> CloudStartIntent? {
        guard let intent = cloudStarts?[owner], intent.job == cloudJobs[owner] else { return nil }
        return intent
    }

    mutating func authorizeCloudStart(_ intent: CloudStartIntent, for owner: String) {
        cloudJobs[owner] = intent.job
        if cloudStarts == nil { cloudStarts = [:] }
        cloudStarts?[owner] = intent
    }

    mutating func clearCloudJob(for owner: String) {
        cloudJobs.removeValue(forKey: owner)
        cloudStarts?[owner] = nil
    }

    mutating func moveToTrash(at date: Date) {
        trashedAt = date
        trashExpiresAt = date.addingTimeInterval(Self.trashLifetime)
    }

    static let trashDays = 7
    static var trashLifetime: TimeInterval { TimeInterval(trashDays * 24 * 60 * 60) }
}

extension Transcript {
    // После декодирования последний блок AAC иногда включает дополнительные
    // миллисекунды. Сокращаем только пересекающие край интервалы в копии
    // для кабинета. Если реплика целиком за краем, не теряем её и не
    // придумываем время — сервер отклонит документ, он останется в очереди.
    func fittingCard(_ duration: Int) -> Self {
        guard cues.contains(where: { $0.end > duration }),
              cues.allSatisfy({ $0.start < duration }) else { return self }
        return Self(speakers: speakers, cues: cues.map { cue in
            guard cue.end > duration else { return cue }
            return Cue(start: cue.start, end: duration, speaker: cue.speaker, text: cue.text)
        })
    }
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
    // Выбор меняется и при удалении, клике или синхронизации. Прокрутку
    // запрашиваем отдельно, только после добавления локальной записи.
    @Published private(set) var lastAddedID: UUID?
    @Published var selected: UUID? { didSet { if oldValue != selected { resetPlayer() } } }
    @Published private(set) var account: CloudAccount?
    @Published private(set) var balanceTime: String?
    private var balanceRefresh: Task<Void, Never>?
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
    // Обмен с кабинетом может параллельно менять working у той же записи.
    // Очередь и её прогресс живут отдельно, в том числе при закрытом окне.
    @Published private var localQueue: [LocalTranscription] = []
    @Published private var localStage: LocalTranscription.State = .running("Распознаём на Mac")
    private var localTask: Task<Void, Never>?
    private let recognizeLocal: LocalTranscription.Recognize
    private var saveTyping: Task<Void, Never>?
    private var syncTyping: Task<Void, Never>?
    // Отправка одной записи и скачивание звука тоже блокируют кнопку.
    // Только полный обмен из таймера или по нажатию вращает стрелку.
    private enum LibraryExchange {
        case sync(since: Date)
        case sendText
        case download
    }
    @Published private var exchange: LibraryExchange?
    @Published private(set) var syncProblem: String?
    private var exchangingLibrary: Bool { exchange != nil }
    var syncStartedAt: Date? {
        if case let .sync(since) = exchange { return since }
        return nil
    }
    @Published private(set) var cloudErrors: [UUID: CloudTranscriptions.Issue] = [:]
    @Published private var cloudRequests = CloudTranscriptions()
    // Sign-out and bulk updates replace account data used by in-flight jobs.
    // Other cloud requests only touch their own row and can run together.
    var syncBusy: Bool { exchangingLibrary || cloudRequests.hasActiveRequests }
    var canStartCloud: Bool { !exchangingLibrary && !authBusy }
    @Published private(set) var authBusy = false
    @Published private(set) var installingModels = false
    private var modelDownload: Task<Void, Error>?
    @Published private(set) var modelSetupProgress: ModelActivity?
    @Published var notice: String? {
        didSet {
            undoRemoval = nil
            // Restart the countdown even when the new message has the same
            // text. A dismissed or replaced message must not close the next one.
            noticeDismissal?.cancel()
            noticeDismissal = nil
            guard notice != nil else { return }
            noticeDismissal = Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { return }
                self?.notice = nil
            }
        }
    }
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
    // integer(forKey:) also returns zero for a missing choice. Zero is a
    // real user preference here and means that the audio never expires.
    @Published var audioRetention = (UserDefaults.standard.object(forKey: "audioRetentionDays") as? Int)
        .flatMap(AudioRetention.init(rawValue:)) ?? .oneYear {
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

    private let root: URL
    // Previous cursors may already have skipped events for cards without text.
    private var cursors = LibraryCursors(filename: "library-cards-sync.json")
    private var supportsRecordingCards: Bool?
    let cloud: Cloud
    let dictionary = DictionarySync()
    private let detector = MeetingDetector()
    private var recorder: Recorder?
    private let makePlayer: (URL) throws -> any LibraryAudioPlayer
    private var player: (any LibraryAudioPlayer)?
    // nil вне жеста. false означает, что до перемотки звук не играл,
    // в том числе если аудиофайл ещё ни разу не открывали.
    private var resumeAfterScrub: Bool?
    private var playerTimer: Timer?
    private var noticeDismissal: Task<Void, Never>?
    private var libraryVisible = false
    private var automaticSyncTask: Task<Void, Never>?
    private var cloudWatchTask: Task<Void, Never>?
    private var cloudPollTask: Task<Void, Never>?
    private var retentionTask: Task<Void, Never>?
    var onRecording: ((Bool) -> Void)?
    var onMeeting: ((String) -> Void)?
    var onDismissMeeting: (() -> Void)?

    init(libraryRoot: URL? = nil, restoreAccount: Bool = true,
         session: (cloud: Cloud, account: CloudAccount)? = nil,
         recognizeLocal: @escaping LocalTranscription.Recognize = LocalTranscription.recognize,
         makePlayer: @escaping (URL) throws -> any LibraryAudioPlayer = { file in
             let player = try AVAudioPlayer(contentsOf: file)
             player.prepareToPlay()
             return player
         }) {
        // В изолированной сессии тестов и транспорт, и аккаунт принадлежат
        // одной временной библиотеке. Системную связку ключей не открываем.
        cloud = session?.cloud ?? Cloud()
        self.makePlayer = makePlayer
        self.recognizeLocal = recognizeLocal
        root = libraryRoot ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Audio2TXT", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let library = root.appendingPathComponent("library.json")
            if FileManager.default.fileExists(atPath: library.path) {
                var loaded = try JSONDecoder().decode([Item].self, from: Data(contentsOf: library))
                // У уже полученной версии курсор синхронизации не изменится.
                // Перепроверяем конфликт сразу при загрузке без запросов и записи на диск.
                for i in loaded.indices {
                    for (key, history) in loaded[i].histories ?? [:] where history.conflict == true {
                        loaded[i].resolveMachineGrouping(key)
                    }
                }
                items = loaded
                cursors.load(in: root)
            }
        } catch { failure = "Не удалось открыть библиотеку. \(error.localizedDescription)" }
        if let session {
            account = session.account
        } else if restoreAccount {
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
        return item.cachedDocument(owner)
    }

    var activeItem: Item? { visibleItems.first { $0.id == selected } }
    func pending(automatic: Bool = false) -> [Item] {
        guard let owner = account?.accountId else { return [] }
        return visibleItems.filter {
            $0.includedInSync(for: owner, automatic: automatic, includeRecordings: supportsRecordingCards == true)
        }
    }

    var isRecording: Bool { recordingSince != nil }
    var canQuit: Bool { !captureBusy && !isRecording }

    // Audio playback, recognition and file transfers run inside this
    // process. A background restart must let them finish and save first.
    var canRestartForUpdate: Bool {
        !playing && working.isEmpty && localQueue.isEmpty && !installingModels && !authBusy && !syncBusy
    }

    var updateActivityChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany([
            $recordingSince.map { $0 == nil }.removeDuplicates().eraseToAnyPublisher(),
            $captureBusy.eraseToAnyPublisher(),
            $playing.eraseToAnyPublisher(),
            $localQueue.map(\.isEmpty).removeDuplicates().eraseToAnyPublisher(),
            $working.map(\.isEmpty).removeDuplicates().eraseToAnyPublisher(),
            $installingModels.eraseToAnyPublisher(),
            $authBusy.eraseToAnyPublisher(),
            $exchange.map { $0 != nil }.eraseToAnyPublisher(),
            $cloudRequests.map(\.hasActiveRequests).removeDuplicates().eraseToAnyPublisher()
        ]).map { _ in () }.eraseToAnyPublisher()
    }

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
        watchCloudJobs()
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
        if !visible { flushTyping() }
        libraryVisible = visible
        restartAutomaticSync()
        if visible { refreshBalance() }
    }

    // Старый индекс не хранил длительность карточки. Для первой отправки
    // текста запрашиваем её у сервера. Ревизию для PATCH оставляем прежней,
    // чтобы не затереть чужую правку, появившуюся до или во время чтения.
    private func submission(_ text: Transcript, link: Item.Remote?, account: CloudAccount) async throws -> Transcript {
        guard let link else { return text }
        var duration = link.durationMs
        if duration == nil, link.hasTranscript == false {
            duration = try await cloud.document(link.id, account: account).entry.duration
            try Task.checkCancellation()
            guard self.account?.accessToken == account.accessToken else { throw CancellationError() }
        }
        guard let duration else { return text }
        return text.fittingCard(duration)
    }

    // Ответ 422 относится к конкретной записи. Оставляем её в очереди
    // до следующего обмена, но не повторяем ни в PUT, ни во втором проходе
    // PATCH этого обмена. Ошибка соединения или авторизации прерывает цикл.
    private func sendEdits(_ account: CloudAccount, issues: inout [UUID: String]) async throws {
        let queued = items.filter { $0.pendingEdits?[account.accountId] != nil }.map(\.id)
        for id in queued where issues[id] == nil {
            do {
                try await sendEdit(id, account: account)
            } catch let error as HTTPFailure where error.status == 422 {
                let title = items.first { $0.id == id }?.title ?? "Запись"
                issues[id] = "\(title) — \(error.localizedDescription)"
            }
        }
    }

    private func sendEdit(_ id: UUID, account: CloudAccount) async throws {
        let owner = account.accountId
        guard let row = items.first(where: { $0.id == id }),
              var edit = row.sendableEdit(owner) else { return }
        try Task.checkCancellation()
        guard self.account?.accessToken == account.accessToken else { throw CancellationError() }
        let saved: CloudDocument
        if let link = row.links[owner] {
            do {
                if let text = edit.document {
                    edit.document = try await submission(text, link: link, account: account)
                }
                saved = try await cloud.patch(edit, id: link.id, version: link.version, account: account)
            } catch let error as HTTPFailure where error.status == 404 {
                // A device may have been offline until after the purge.
                // Let the incoming deletion detach the row, never PUT it.
                return
            }
        } else {
            let upload = row.firstUpload(owner)
            guard let document = upload.text, document.emptyIndex == nil else { return }
            let submitted = document.submitted
            edit.document = submitted
            let date: Date?
            if case .move(let moved) = edit.trash { date = moved } else { date = nil }
            // A recording made and trashed offline must arrive in trash
            // directly. Do not briefly expose it in the active library.
            let first = try await cloud.saveText(id: row.id, title: row.title,
                duration: row.durationMs, recordedAt: row.recordedAt,
                document: submitted, trashedAt: date, edited: upload.edited, account: account)
            if (edit.title != nil && first.title != edit.title) ||
                (edit.trash != nil && (first.trashedAt == nil) != (date == nil)) {
                // A previous PUT may already have succeeded before its
                // response was lost. Reuse that job and its revision.
                var metadata = edit
                metadata.document = nil
                saved = try await cloud.patch(metadata, id: first.id, version: first.version, account: account)
            } else {
                saved = try await cloud.document(first.id, account: account)
            }
        }
        try Task.checkCancellation()
        guard self.account?.accessToken == account.accessToken else { throw CancellationError() }
        try update(row.id) { row in
            // Never acknowledge the text merely because PATCH returned.
            // A 409 can yield the other editor's version, and the user
            // can continue typing while this request is in flight.
            let sent = edit.document
            edit.document = nil
            row.acknowledge(edit, owner: owner)
            row.apply(saved, owner: owner, sent: sent)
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
            !isBusy(item) && item.cloudJobs.isEmpty &&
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

    // A keystroke changes the live model immediately, so a second keystroke
    // or an in-flight pull cannot edit a stale copy. Coalesce whole-library
    // JSON writes and flush the final batch on close, selection change or quit.
    func editTranscript(_ item: Item, key: String, document: Transcript,
                        typing: Bool = false, history: TranscriptHistory? = nil) {
        guard let i = items.firstIndex(where: { $0.id == item.id }),
              items[i].editorKey(account?.accountId) == key else { return }
        if let history { items[i].putHistory(history, key) }
        items[i].writeText(document, key: key)
        saveTyping?.cancel()
        saveTyping = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.flushTyping()
        }
        if !typing { flushTyping() }
        scheduleTextSync()
    }

    func flushTyping() {
        guard saveTyping != nil else { return }
        saveTyping?.cancel()
        saveTyping = nil
        report { try transaction { _ in } }
    }

    private func scheduleTextSync() {
        syncTyping?.cancel()
        guard libraryVisible, automaticSyncEnabled, let owner = account?.accountId else { return }
        syncTyping = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.libraryVisible, self.automaticSyncEnabled,
                  self.account?.accountId == owner else { return }
            // A later keystroke may supersede a sleeping timer. Once a real
            // exchange begins let it finish and rebase the newer draft.
            self.syncTyping = nil
            await self.synchronize(automatic: true)
        }
    }

    func sameRevision(_ item: Item, key: String, snapshot: Transcript) -> Bool {
        guard let current = items.first(where: { $0.id == item.id }),
              current.editorKey(account?.accountId) == key,
              current.links[key]?.documentVersion == item.links[key]?.documentVersion else { return false }
        return snapshot.matches(current.workingText(key)?.editable)
    }

    func resolveTranscript(_ item: Item, key: String, current: Transcript, result: Transcript,
                           history: TranscriptHistory) {
        report {
            try update(item.id) {
                $0.putHistory(history, key)
                if result.matches($0.cachedDocument(key)?.editable) {
                    $0.clearTextEdit(key)
                } else if !current.matches(result) || item.history(key).conflict == true {
                    $0.writeText(result, key: key)
                }
            }
            scheduleTextSync()
        }
    }

    func fetchOriginal(_ item: Item, owner: String) async -> Transcript? {
        guard let user = account, user.accountId == owner, let link = item.links[owner] else { return nil }
        do {
            let response = try await cloud.document(link.id, account: user)
            guard account?.accessToken == user.accessToken else { return nil }
            guard let original = response.original?.editable else {
                failure = "Сервер не вернул исходную расшифровку."
                return nil
            }
            try update(item.id) {
                var history = $0.history(owner)
                history.original = original
                $0.putHistory(history, owner)
            }
            return original
        } catch { failure = error.localizedDescription; return nil }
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
        // Перенос ставится в очередь и доступен офлайн. Дожидаемся только
        // выполняющейся операции самой записи, чтобы сохранить её результат.
        !isBusy(item) && item.cloudJobs.isEmpty
    }

    func removeFromMac(_ id: UUID) {
        guard let item = visibleItems.first(where: { $0.id == id }), canRemoveFromMac(item) else { return }
        report {
            let date = Date()
            try update(id) {
                $0.setTrashDate(date, account: account?.accountId)
            }
            selectAfterRemoving(id)
            notice = "Запись в «Недавно удалённых» на \(Item.trashDays) дней"
            undoRemoval = id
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
        if let draft = item.pendingEdits?[owner]?.document {
            item.cabinetTexts[owner] = draft
            if item.detachedCabinetVersions == nil { item.detachedCabinetVersions = [:] }
            item.detachedCabinetVersions?[owner] = 1
            item.histories?[owner]?.conflict = nil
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
                $0.setTrashDate(nil, account: account?.accountId)
            }
            selected = id
            notice = "Запись восстановлена"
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
        panel.nameFieldStringValue = transcript.fileName(for: format)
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

    func copyTranscriptFile(_ transcript: TranscriptExport, for id: UUID,
                            clipboard: NSPasteboard = .general) {
        do {
            // У записи из кабинета папки ещё может не быть. Копия живёт
            // вместе с записью и остаётся доступной после закрытия приложения.
            let directory = folder(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let copies = directory.appendingPathComponent("Clipboard", isDirectory: true)
            let name = transcript.fileName(for: .txt)
            // Заменяем только служебную папку с одним TXT. После переименования
            // прежняя копия исчезает вместе со старым именем, а при ошибке
            // записи прежний файл и ссылка в буфере остаются доступны.
            let file = FileWrapper(regularFileWithContents: try transcript.data(for: .txt))
            let snapshot = FileWrapper(directoryWithFileWrappers: [name: file])
            try snapshot.write(to: copies, options: .atomic, originalContentsURL: nil)
            let target = copies.appendingPathComponent(name)

            // Publish the file URL after writing the TXT. Apps that accept
            // pasted files can then attach it without treating it as text.
            clipboard.clearContents()
            if clipboard.writeObjects([target as NSURL]) {
                notice = "TXT-файл скопирован"
            } else {
                failure = "Не удалось скопировать TXT-файл."
            }
        } catch { failure = "Не удалось сохранить TXT-файл. \(error.localizedDescription)" }
    }

    func skipMeetingSuggestion() { detector.dismissSuggestion() }

    func startRecording() async {
        guard recorder == nil, !captureBusy else { return }
        // Keep microphone onboarding explicit. Only the actual system audio
        // request can tell if Core Audio can open the private tap.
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
        // Первая запись на диск может завершиться ошибкой, пока главный
        // поток ещё ждёт возврата из start(). Не теряем это прерывание.
        var earlyFailure: Error?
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
                    guard let self, let capture else { return }
                    if self.recorder == nil && self.captureBusy {
                        earlyFailure = error
                        return
                    }
                    guard self.recorder === capture, !self.captureBusy else { return }
                    await self.stopRecording()
                    self.failure = "Запись прервана. \(error.localizedDescription)"
                }
            }
            try await capture.start()
            recordingAccessIssue = nil
            recorder = capture
            recordingOwner = owner
            recordingSince = Date()
            if let earlyFailure {
                captureBusy = false
                await stopRecording()
                failure = "Запись прервана. \(earlyFailure.localizedDescription)"
            } else {
                onRecording?(true)
            }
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
            try addRecording(item)
        } catch {
            failure = "Не удалось завершить запись. \(error.localizedDescription)\n\(capture.directory.path)"
        }
    }

    private func addRecording(_ item: Item) throws {
        try transaction { $0.append(item) }
        selected = item.id
        lastAddedID = item.id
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
            try addRecording(item)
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

    func cancelModelDownload() {
        modelDownload?.cancel()
    }

    @discardableResult
    func setupModels(includeEditor: Bool = false) async -> Bool {
        guard !installingModels else { return false }
        installingModels = true
        defer {
            modelDownload = nil
            modelSetupProgress = nil
            installingModels = false
        }
        // При обновлении распознавание уже доступно. По кнопке в настройках
        // диктовки докачиваем только редактор, не переустанавливая окружение.
        let needsSpeech = !FileManager.default.fileExists(atPath: models.appendingPathComponent("ready").path)
        let download = Task { [weak self, models] in
            try await Offline.setup(models: models, includeEditor: includeEditor, needsSpeech: needsSpeech) { progress in
                self?.modelSetupProgress = progress
            }
        }
        modelDownload = download
        let result = await download.result
        // Установщик мог успеть записать маркер прямо перед отменой. Сохраняем
        // готовый комплект, но не запускаем отложенное распознавание записи.
        modelsReady = FileManager.default.fileExists(atPath: models.appendingPathComponent(Offline.modelMarker).path)
        guard !download.isCancelled else { return false }
        if case .failure(let error) = result {
            failure = error.localizedDescription
            return false
        }
        notice = "Локальные модели готовы."
        return modelsReady
    }

    func isBusy(_ item: Item) -> Bool {
        working[item.id] != nil || localState(for: item) != nil
    }

    func localState(for item: Item) -> LocalTranscription.State? {
        guard let index = localQueue.firstIndex(where: { $0.itemID == item.id }) else { return nil }
        // Ведём отсчёт с текущего задания. Удаление из середины сразу
        // меняет номера во всех представлениях без переписывания подписей.
        return index == 0 ? localStage : .waiting(index + 1)
    }

    func transcribe(_ item: Item) async {
        guard item.audioFile != nil, !isBusy(item) else { return }
        let job = LocalTranscription(itemID: item.id, speakers: distinguishSpeakers,
                                     dictionary: dictionary.value, owner: account?.accountId)
        if !modelsReady {
            // Отмена установки отменяет и исходное нажатие. За время
            // скачивания пользователь мог занять эту запись другой операцией.
            guard await setupModels(), !isBusy(item) else { return }
        }
        localQueue.append(job)
        if localQueue.count == 1 { startNextLocal() }
    }

    func cancelLocalTranscription(_ id: UUID) {
        guard let index = localQueue.firstIndex(where: { $0.itemID == id }) else { return }
        if index > 0 {
            localQueue.remove(at: index)
            return
        }
        // Голову очереди снимает только завершившаяся задача. Пока движок
        // освобождает текущий блок, следующий файл не расходует память на модели.
        localStage = .stopping
        localTask?.cancel()
    }

    private func startNextLocal() {
        guard let job = localQueue.first else { return }
        localStage = .running("Распознаём на Mac")
        localTask = Task {
            defer {
                localTask = nil
                localQueue.removeFirst()
                startNextLocal()
            }
            // Запись могла попасть в корзину при синхронизации во время ожидания.
            guard !Task.isCancelled, let item = visibleItems.first(where: { $0.id == job.itemID }),
                  let file = audio(item) else { return }
            await runLocal(job, item: item, file: file)
        }
    }

    private func runLocal(_ job: LocalTranscription, item: Item, file: URL) async {
        do {
            let data = try await recognizeLocal(job, file, models, item.duration) { [weak self] stage, percent in
                // Позднее событие старого запуска не должно менять статус
                // даже при немедленном повторе той же записи.
                guard let self, self.localQueue.first === job, self.localStage != .stopping else { return }
                let next = LocalTranscription.State.running("\(percent)% · \(stage)")
                if self.localStage != next { self.localStage = next }
            }
            // WebKit мог уже вернуть данные, когда пользователь нажал
            // «Отменить». До записи результата больше нет точек приостановки.
            try Task.checkCancellation()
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
            text = job.dictionary.apply(to: text, distinguishSpeakers: job.speakers)
            // The shared decoder checks timestamps against the decoded
            // frame count. Playback metadata may round an AAC tail differently.
            try update(item.id) {
                if let canonicalDuration { $0.duration = Double(canonicalDuration) / 1000 }
                $0.offerRecognition(text, key: $0.editorKey(job.owner))
                $0.transcriptionSavedAt = Date()
            }
            UsageStatistics.shared.record(.transcriptOK)
            scheduleTextSync()
        } catch {
            // Прерванный процесс разработки может вернуть ошибку выхода
            // вместо CancellationError. Обе формы отмены завершаются тихо.
            if !Task.isCancelled {
                if !(error is CancellationError) { UsageStatistics.shared.record(.transcriptError) }
                failure = "\(item.title) – \(error.localizedDescription)"
            }
        }
    }

    func signIn() {
        guard !authBusy else { return }
        report { try cloud.beginSignIn() }
    }

    func handleSignInCallback(_ url: URL) async -> Bool {
        // Проверку попытки и state выполняет finishSignIn. Существующий
        // сеанс нужен до успешного обмена кода, в том числе при отмене.
        guard !authBusy else { return false }
        authBusy = true
        defer { authBusy = false }
        do {
            guard let signedIn = try await cloud.finishSignIn(url) else { return false }
            let previous = account
            resetCloudSession()
            account = signedIn
            refreshBalance()
            cloud.selectDictionary(dictionary, account: account, legacy: .empty)
            selectPreferences(account?.accountId)
            restartAutomaticSync()
            watchCloudJobs()
            if activeItem == nil { selected = visibleItems.first?.id }
            notice = "Вход выполнен."
            if let previous, previous.accessToken != signedIn.accessToken {
                try? await cloud.revoke(previous)
            }
            return true
        } catch {
            failure = error.localizedDescription
            return false
        }
    }

    // Задания и словарь остаются в профиле владельца. Не показываем
    // старый статус и баланс, пока подгружается другой кабинет.
    private func resetCloudSession() {
        resetPlayer()
        cloudWatchTask?.cancel()
        cloudWatchTask = nil
        cloudPollTask?.cancel()
        cloudRequests = CloudTranscriptions()
        cloudErrors.removeAll()
        balanceRefresh?.cancel()
        balanceTime = nil
        supportsRecordingCards = nil
        syncProblem = nil
    }

    func signOut() async {
        guard let current = account, !authBusy, !syncBusy else { return }
        authBusy = true
        defer { authBusy = false }
        do {
            try cloud.forget()
            resetCloudSession()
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

    private func refreshBalance() {
        guard let current = account else { return }
        balanceRefresh?.cancel()
        let cloud = cloud
        balanceRefresh = Task { [weak self] in
            let balance = try? await cloud.balance(account: current)
            // A response from a previous login or superseded request cannot
            // replace the balance for the account currently shown in the menu.
            guard !Task.isCancelled, let self, self.account?.accessToken == current.accessToken else { return }
            self.balanceTime = balance?.displayTime

            // Минуты в меню округлены. Для каждой записи сравниваем точную
            // цену с доступной суммой после резервов. Пополнение снимает
            // предупреждение, но не даёт нового согласия на списание.
            if let available = balance?.availableKopecks {
                for (id, issue) in self.cloudErrors {
                    if case let .insufficientFunds(price?) = issue, available >= price {
                        self.cloudErrors[id] = nil
                    }
                }
            }
        }
    }

    func openEditor(_ item: Item) {
        if let link = remote(item) { NSWorkspace.shared.open(cloud.editor(link.id)) }
    }

    func sendText(_ item: Item) async {
        guard let user = account, !syncBusy else { return }
        exchange = .sendText
        defer { exchange = nil }
        guard item.workingText(item.editorKey(user.accountId))?.emptyIndex == nil else { failure = "Заполните пустую реплику."; return }
        var issues = [UUID: String]()
        await upload([item], to: user, issues: &issues)
        if let issue = issues[item.id] { failure = issue; return }
        if !Task.isCancelled {
            do {
                try await sendEdit(item.id, account: user)
                guard let row = items.first(where: { $0.id == item.id }) else { return }
                if row.history(user.accountId).conflict == true {
                    notice = "Сравните изменения в расшифровке."
                } else if row.pendingEdits?[user.accountId]?.document != nil {
                    notice = "На Mac остались неотправленные правки."
                } else {
                    notice = "Текст отправлен в кабинет."
                }
            } catch { failure = error.localizedDescription }
        }
    }

    // The toolbar and timer run the same exchange, even when there are no
    // pending uploads. A failed pull must not resurrect stale cabinet copies.
    func synchronize(automatic: Bool = false) async {
        guard let user = account, !syncBusy else { return }
        // Пополнить счёт можно и с другого устройства, не закрывая библиотеку.
        if !automatic || cloudErrors.values.contains(where: \.needsFunds) { refreshBalance() }
        exchange = .sync(since: Date())
        defer {
            exchange = nil
            watchCloudJobs()
        }
        // Give an in-flight poll its turn to apply a completed job before
        // reading a delta. During this exchange the watcher cannot start one.
        await cloudPollTask?.value
        do {
            // Profile and library are independent. An old server without
            // preference routes should still be able to transfer transcripts.
            var profileOK = false
            do { profileOK = try await syncProfile(user, automatic: automatic) }
            catch { try Task.checkCancellation() }
            var issues = [UUID: String]()
            try await sendEdits(user, issues: &issues)
            try await pull(user)
            try Task.checkCancellation()
            await upload(pending(automatic: automatic), to: user, issues: &issues)
            try Task.checkCancellation()
            // После 409 или ввода во время загрузки остаётся новый черновик.
            // Второй проход не должен снова отправить уже отклонённую запись.
            if items.contains(where: { issues[$0.id] == nil && $0.sendableEdit(user.accountId)?.document != nil }) {
                try await sendEdits(user, issues: &issues)
            }
            try Task.checkCancellation()
            let details = issues.values.sorted().joined(separator: "\n")
            syncProblem = issues.isEmpty ? nil : details
            if !automatic, !issues.isEmpty {
                failure = details
            } else if !automatic {
                if items.contains(where: { $0.history(user.accountId).conflict == true }) {
                    notice = "Есть расхождения в расшифровках. Откройте отмеченные записи для сравнения."
                } else if items.contains(where: { $0.pendingEdits?[user.accountId]?.document != nil || $0.localText?.emptyIndex != nil }) {
                    notice = "На Mac остались неотправленные правки."
                } else {
                    notice = profileOK ? "Синхронизация завершена." : "Записи синхронизированы. Словарь или настройки не обновились."
                }
            }
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                syncProblem = error.localizedDescription
                if !automatic { failure = error.localizedDescription }
            }
        }
        if !automatic && !Task.isCancelled {
            await refreshCloudJobs(user, background: false)
        }
    }

    private func upload(_ list: [Item], to current: CloudAccount, issues: inout [UUID: String]) async {
        for queued in list where issues[queued.id] == nil {
            guard !Task.isCancelled else { break }
            // A previous upload can suspend the batch long enough for the user
            // to move a later entry to the trash. Resolve it again before sending.
            guard let item = visibleItems.first(where: { $0.id == queued.id }),
                  item.cloudJobs[current.accountId] == nil else { continue }
            // Existing links from older servers always represent a document.
            if let link = item.links[current.accountId], link.hasTranscript != false { continue }
            // A linked empty card with a draft is filled by sendEdits via
            // PATCH. Sending a second PUT would upload an older local copy.
            if item.links[current.accountId] != nil && item.pendingEdits?[current.accountId]?.document != nil { continue }
            let upload = item.firstUpload(current.accountId)
            if upload.text == nil && (supportsRecordingCards != true || item.audioFile == nil) { continue }
            if upload.text?.emptyIndex != nil { continue }
            working[item.id] = "Загружаем текст"
            do {
                try update(item.id) { $0.beginUpload(owner: current.accountId) }
                let entry: CloudEntry
                var sent: Transcript?
                if let text = upload.text {
                    let document = try await submission(text.submitted, link: item.links[current.accountId], account: current)
                    sent = document
                    entry = try await cloud.saveText(id: item.id, title: item.title,
                        duration: item.durationMs, recordedAt: item.recordedAt, document: document,
                        edited: upload.edited, account: current)
                } else {
                    entry = try await cloud.saveRecording(id: item.id, title: item.title,
                        duration: item.durationMs, recordedAt: item.recordedAt, account: current)
                }
                // Retry may return a finished document. In that case read
                // the canonical edited version, even if we only sent a card.
                let result = entry.hasTranscript == false ? CloudDocument(entry: entry, document: nil)
                    : try await cloud.document(entry.id, account: current)
                try update(item.id) {
                    if $0.title != item.title {
                        let title = $0.title
                        $0.enqueue(current.accountId) { $0.title = title }
                    }
                    $0.apply(result, owner: current.accountId, sent: sent)
                }
            } catch {
                issues[item.id] = "\(item.title) — \(error.localizedDescription)"
            }
            working[item.id] = nil
        }
    }

    private func pull(_ current: CloudAccount) async throws {
        let owner = current.accountId
        let linked = Set(items.compactMap { $0.links[owner]?.id })
        let changes = try await cloud.changes(account: current, cursor: cursors[owner])
        supportsRecordingCards = changes.supportsRecordingCards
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
                let result = entry.hasTranscript == false ? CloudDocument(entry: entry, document: nil)
                    : try await cloud.document(entry.id, account: current)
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
            var completedJobs = [UUID]()
            try transaction { records in
                var indices = [UUID: Int]()
                var unlinkedCards = Set<UUID>()
                for i in records.indices {
                    let id = records[i].id
                    indices[id] = i
                    if let link = records[i].links[owner], removed.contains(link.id) {
                        Self.detachCabinetCopy(&records[i], owner: owner)
                        if link.hasTranscript == false { unlinkedCards.insert(id) }
                    } else if let entry = metadata[id] {
                        records[i].applyMetadata(entry, owner: owner)
                    }
                }
                for (id, result) in documents {
                    if let id, let i = indices[id] {
                        if let job = records[i].cloudJobs[owner],
                           job == result.entry.id || job == result.entry.transcriptionJobId {
                            completedJobs.append(id)
                        }
                        records[i].apply(result, owner: owner)
                    } else if id == nil {
                        records.append(Self.imported(result, owner: owner))
                    }
                }
                // A card fetched on another device had no local contents to
                // preserve. Keep the original with its audio and any text.
                records.removeAll { row in
                    unlinkedCards.contains(row.id) && row.links.isEmpty && row.audioFile == nil
                        && row.localText == nil && row.cabinetTexts.isEmpty
                }
            }
            for id in completedJobs {
                cloudRequests.setStatus(nil, for: id)
                cloudErrors[id] = nil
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
        exchange = .download
        working[item.id] = "Скачиваем аудио"
        defer { exchange = nil; working[item.id] = nil }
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

    // A sync or audio download also uses working, but only recognition gets
    // a spinner. A priced job waiting for a click has no background work.
    func recognizing(_ item: Item) -> Bool {
        if let local = localState(for: item) {
            if case .waiting = local { return false }
            return true
        }
        if cloudRequests.isActive(item.id) { return true }
        return cloudErrors[item.id] == nil && cloudProgress(for: item) != nil
    }

    func hasCloudJob(_ item: Item) -> Bool {
        guard let owner = account?.accountId else { return false }
        return item.cloudJobs[owner] != nil
    }

    private func cloudPhase(for item: Item, owner: String) -> CloudTranscriptions.Phase? {
        guard let status = cloudRequests.statuses[item.id], item.cloudJobs[owner] == status.job else { return nil }
        return status.phase
    }

    func needsCloudStart(_ item: Item) -> Bool {
        guard let owner = account?.accountId else { return false }
        return !cloudRequests.isActive(item.id) && cloudPhase(for: item, owner: owner) == .ready
            && item.cloudStart(for: owner) == nil
    }

    // После отправки файла working очищается, а задание продолжает работать
    // на сервере. Список и открытая карточка должны переключаться на него вместе.
    func transcriptionProgress(for item: Item) -> String? {
        if let local = localState(for: item) { return local.message }
        if let activity = working[item.id] { return activity }
        guard cloudErrors[item.id] == nil else { return nil }
        return cloudProgress(for: item)
    }

    private func cloudProgress(for item: Item) -> String? {
        guard let owner = account?.accountId, item.cloudJobs[owner] != nil, !needsCloudStart(item) else { return nil }
        if cloudRequests.isActive(item.id) { return "Запускаем расшифровку…" }
        if case let .processing(message) = cloudPhase(for: item, owner: owner) { return message }
        return "Проверяем облачную расшифровку…"
    }

    func cloudTranscribe(_ selection: Item) async {
        guard let current = account, canStartCloud,
              let item = visibleItems.first(where: { $0.id == selection.id }),
              !isBusy(item), !cloudRequests.isActive(item.id) else { return }
        let owner = current.accountId
        // A delayed click can arrive after the poll replaced the job with
        // its result. Compare both so a cleared job cannot look like a new one.
        guard selection.cloudJobs[owner] == item.cloudJobs[owner],
              selection.links[owner]?.id == item.links[owner]?.id else { return }
        let dictionary = dictionary.value
        if let job = item.cloudJobs[owner] {
            // A job priced by an older build or after a rejected start has
            // already uploaded audio. This click authorizes only its start.
            guard needsCloudStart(item) else { return }
            cloudErrors[item.id] = nil
            let card = item.links[owner]?.id
            do { try update(item.id) { $0.authorizeCloudStart(.init(job: job, dictionary: dictionary, cardID: card, preview: item.links[owner]?.hasTranscript != false), for: owner) } }
            catch { cloudErrors[item.id] = .init(error.localizedDescription) }
            watchCloudJobs(wake: true)
            return
        }

        guard let file = audio(item), cloudRequests.begin(item.id) else { return }
        let speakers = distinguishSpeakers
        cloudErrors[item.id] = nil
        working[item.id] = "Готовим звук"
        defer {
            working[item.id] = nil
            cloudRequests.finish(item.id)
            watchCloudJobs(wake: true)
        }
        let card: String?
        let job: String
        do {
            card = try await recordingCardForCloudJob(item, account: current)
            job = try await AudioImport.withUploadAudio(from: file) { audio in
                return try await cloud.upload(audio, title: item.title, recordedAt: item.recordedAt,
                                              distinguishSpeakers: speakers, account: current) { [weak self] stage in
                    self?.working[item.id] = stage
                }
            }
        } catch {
            cloudErrors[item.id] = .init(error.localizedDescription, title: "Не удалось отправить звук")
            return
        }
        do {
            try update(item.id) {
                $0.authorizeCloudStart(.init(job: job, dictionary: dictionary, cardID: card, preview: $0.links[owner]?.hasTranscript != false), for: owner)
            }
        } catch { cloudErrors[item.id] = .init(error.localizedDescription) }
    }

    private func recordingCardForCloudJob(_ item: Item, account: CloudAccount) async throws -> String? {
        let owner = account.accountId
        if let link = item.links[owner] { return link.id }
        guard supportsRecordingCards != false, item.accountScope == nil, item.localText == nil,
              item.removedCabinetOwners?.contains(owner) != true else { return nil }
        let entry: CloudEntry
        do {
            entry = try await cloud.saveRecording(id: item.id, title: item.title, duration: item.durationMs,
                                                  recordedAt: item.recordedAt, account: account)
        } catch let error as HTTPFailure where error.status == 404 {
            // An older server still accepts the existing audio upload path.
            supportsRecordingCards = false
            return nil
        }
        let result = entry.hasTranscript == false ? CloudDocument(entry: entry, document: nil)
            : try await cloud.document(entry.id, account: account)
        try update(item.id) {
            if $0.title != item.title {
                let title = $0.title
                $0.enqueue(owner) { $0.title = title }
            }
            $0.apply(result, owner: owner)
        }
        return entry.id
    }

    private func jobsToRefresh(owner: String, background: Bool) -> [(UUID, String)] {
        visibleItems.compactMap { item in
            guard let job = item.cloudJobs[owner], !cloudRequests.isActive(item.id) else { return nil }
            // Once it needs a click, a priced job has no work to do in the
            // background. A manual sync still checks if it changed elsewhere.
            if background && cloudPhase(for: item, owner: owner) == .ready && item.cloudStart(for: owner) == nil {
                return nil
            }
            return (item.id, job)
        }
    }

    private func watchCloudJobs(wake: Bool = false) {
        guard let current = account, !jobsToRefresh(owner: current.accountId, background: true).isEmpty,
              wake || cloudWatchTask == nil else { return }
        // A newly authorized start must not inherit another job's retry delay.
        // Keep any in-flight GET batch; the new watcher can join it.
        cloudWatchTask?.cancel()
        cloudWatchTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.cloudWatchTask = nil } }
            while !Task.isCancelled {
                guard let self, self.account?.accessToken == current.accessToken,
                      !self.jobsToRefresh(owner: current.accountId, background: true).isEmpty else { return }
                if !self.exchangingLibrary { await self.refreshCloudJobs(current, background: true) }
                let pending = self.jobsToRefresh(owner: current.accountId, background: true)
                guard !pending.isEmpty else { return }
                let retrying = pending.allSatisfy { self.cloudErrors[$0.0] != nil }
                do { try await Task.sleep(for: .seconds(retrying ? 30 : 4)) } catch { return }
            }
        }
    }

    private func refreshCloudJobs(_ current: CloudAccount, background: Bool) async {
        guard account?.accessToken == current.accessToken, !Task.isCancelled else { return }
        if let cloudPollTask { await cloudPollTask.value; return }
        let pending = jobsToRefresh(owner: current.accountId, background: background)
        guard !pending.isEmpty else { return }
        let task = Task { [self] in
            defer { cloudPollTask = nil }
            await withTaskGroup(of: Void.self) { group in
                for (id, job) in pending {
                    group.addTask { await self.refreshCloudJob(id, job: job, account: current, mayStart: background) }
                }
            }
        }
        cloudPollTask = task
        await task.value
    }

    private func refreshCloudJob(_ id: UUID, job: String, account current: CloudAccount, mayStart: Bool) async {
        let owner = current.accountId
        // A GET may finish after sign-out, removal, or a sync that already
        // obtained this document. Never apply it to a different job/session.
        func currentItem() -> Item? {
            guard !Task.isCancelled, account?.accessToken == current.accessToken else { return nil }
            return visibleItems.first { $0.id == id && $0.cloudJobs[owner] == job }
        }
        guard currentItem() != nil else { return }
        do {
            let status = try await cloud.job(job, account: current)
            guard let item = currentItem() else { return }
            switch status.state {
            case "done":
                // The server resolves a linked processing job to its card,
                // including when another device has already synced the text.
                let result = try await cloud.document(job, account: current)
                guard currentItem() != nil else { return }
                try update(id) { $0.apply(result, owner: owner) }
                cloudRequests.setStatus(nil, for: id)
                cloudErrors[id] = nil
                notice = "«\(item.title)» — облачная расшифровка готова."
            case "priced":
                let state = CloudTranscriptions.Status(job: job, phase: .ready)
                if cloudRequests.statuses[id] != state { cloudRequests.setStatus(state, for: id) }
                // При ручной синхронизации достаточно ответа самого задания,
                // даже если отдельный запрос баланса не удался.
                if item.cloudStart(for: owner) != nil ||
                    (cloudErrors[id]?.needsFunds == true && status.shortageKopecks == 0) {
                    cloudErrors[id] = nil
                }
                if mayStart && !exchangingLibrary, let intent = item.cloudStart(for: owner) {
                    try await startCloudJob(id, with: intent, priceKopecks: status.priceKopecks, account: current)
                }
            case "failed", "cancelled":
                try update(id) { $0.clearCloudJob(for: owner) }
                cloudRequests.setStatus(nil, for: id)
                cloudErrors[id] = .init(status.message)
            default:
                let state = CloudTranscriptions.Status(job: job, phase: .processing(status.progressMessage))
                if cloudRequests.statuses[id] != state { cloudRequests.setStatus(state, for: id) }
                cloudErrors[id] = nil
            }
        } catch {
            guard currentItem() != nil else { return }
            if (error as? HTTPFailure)?.status == 404 {
                report { try update(id) { $0.clearCloudJob(for: owner) } }
                cloudRequests.setStatus(nil, for: id)
            }
            cloudErrors[id] = .init(error.localizedDescription, title: "Не удалось проверить статус")
        }
    }

    private func startCloudJob(_ id: UUID, with intent: CloudStartIntent, priceKopecks: Int?,
                               account: CloudAccount) async throws {
        guard cloudRequests.begin(id) else { return }
        defer { cloudRequests.finish(id) }
        if let card = intent.cardID {
            // Linkage is an idempotent metadata action. Resolve it before
            // consuming consent or requesting the paid launch.
            do {
                try await cloud.linkTranscription(intent.job, to: card, preview: intent.preview == true, account: account)
            } catch let error as HTTPFailure where error.status == 404 || error.status == 409 {
                try update(id) { $0.cloudStarts?[account.accountId] = nil }
                cloudErrors[id] = .init(error.localizedDescription)
                return
            }
        }
        // Consume the exact intent before sending the only paid request. If
        // the response is lost, the next poll reads the job instead of
        // replaying a charge. An explicit balance rejection keeps the job.
        try update(id) { $0.cloudStarts?[account.accountId] = nil }
        defer { refreshBalance() }
        do {
            try await cloud.start(intent.job, account: account, dictionary: intent.dictionary)
            cloudRequests.setStatus(.init(job: intent.job, phase: .processing("Расшифровываем в облаке…")), for: id)
            cloudErrors[id] = nil
        } catch let error as HTTPFailure where error.isBalanceRejection {
            // Сервер явно отказал до запуска. Сохраняем готовое задание
            // для повторного клика без новой отправки аудио.
            cloudErrors[id] = .insufficientFunds(priceKopecks: priceKopecks)
        } catch {
            // A missing response is resolved by reading the same job.
            cloudRequests.setStatus(nil, for: id)
            cloudErrors[id] = .init(error.localizedDescription)
        }
    }

    private func report(_ operation: () throws -> Void) {
        do { try operation() } catch { failure = error.localizedDescription }
    }
}

enum Offline {
    private static let modelProgressPrefix = "audio2txt-models "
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

    static func setup(models: URL, includeEditor: Bool, needsSpeech: Bool,
                      onProgress: @escaping @MainActor @Sendable (ModelActivity) -> Void) async throws {
        guard let setup = Bundle.main.url(forResource: "setup-models", withExtension: "sh"),
              let uv = Bundle.main.url(forAuxiliaryExecutable: "uv"),
              let script = Bundle.main.url(forResource: "offline", withExtension: "py") else {
            throw AppError.message("В сборке отсутствует установщик локальных моделей.")
        }
        if includeEditor && !needsSpeech {
            try await launch(models.appendingPathComponent("python/bin/python").path,
                             ["-I", script.path, "editor", models.path], onProgress: onProgress)
        } else {
            try await launch("/bin/bash", [setup.path, uv.path, script.path, models.path,
                                          includeEditor ? "dictation" : "speech"], onProgress: onProgress)
        }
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
                               onProgress: (@MainActor @Sendable (ModelActivity) -> Void)? = nil) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = onProgress == nil ? FileHandle.nullDevice : pipe
        process.standardError = pipe
        try Task.checkCancellation()
        try process.run()
        let output = Task.detached(priority: .userInitiated) {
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
                    if let onProgress, line.hasPrefix(modelProgressPrefix),
                       let progress = try? decoder.decode(ModelActivity.self,
                           from: Data(line.dropFirst(modelProgressPrefix.count).utf8)) {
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
        }
        // Регистрируем обработчик после run(), когда уже есть процесс.
        // Если отменили во время запуска, Swift сразу вызовет onCancel.
        // На macOS interrupt отправляет SIGINT всей группе установщика,
        // включая uv и curl. Python успевает убрать временную папку.
        try await withTaskCancellationHandler {
            try await output.value
        } onCancel: {
            // Прерываем и распознавание в Python-сборке. output.value
            // дождётся выхода процесса перед стартом следующей записи.
            if process.isRunning { process.interrupt() }
        }
    }
}
