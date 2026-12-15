import Foundation

// Only these five preferences travel with the account. Device permissions,
// keyboard shortcuts, retention and the choice to sync itself stay local.
struct AccountPreferences: Codable, Equatable {
    var revision = 0
    var theme = "system"
    var textSize = "standard"
    var diarize = true
    var exportSpeakers = true
    var exportTimes = false

    #if os(iOS)
    static let themeKey = "appearance"
    #else
    static let themeKey = "audioTheme"
    #endif

    static func local(_ defaults: UserDefaults = .standard) -> Self {
        Self(theme: defaults.string(forKey: themeKey) ?? "system",
             textSize: defaults.string(forKey: "audioTextScale") ?? "standard",
             diarize: defaults.object(forKey: "distinguishSpeakers") as? Bool ?? true,
             exportSpeakers: defaults.object(forKey: "exportSpeakers") as? Bool ?? true,
             exportTimes: defaults.bool(forKey: "exportTimes"))
    }

    func store(_ defaults: UserDefaults = .standard) {
        defaults.set(theme, forKey: Self.themeKey)
        defaults.set(textSize, forKey: "audioTextScale")
        defaults.set(diarize, forKey: "distinguishSpeakers")
        defaults.set(exportSpeakers, forKey: "exportSpeakers")
        defaults.set(exportTimes, forKey: "exportTimes")
    }

    // Only fields edited on this device since the last successful sync can
    // replace a server setting. A first connection adopts an existing profile.
    func overlay(on server: Self, base: Self?) -> Self {
        guard let base else {
            if server.revision == 0 { var copy = self; copy.revision = 0; return copy }
            return server
        }
        var result = server
        if theme != base.theme { result.theme = theme }
        if textSize != base.textSize { result.textSize = textSize }
        if diarize != base.diarize { result.diarize = diarize }
        if exportSpeakers != base.exportSpeakers { result.exportSpeakers = exportSpeakers }
        if exportTimes != base.exportTimes { result.exportTimes = exportTimes }
        return result
    }
}

// This is an outbox entry in library.json, keyed by owner. Missing trash
// means "do not change". Restore explicitly encodes JSON null. An old local
// trash entry has no outbox entry and never becomes a remote delete.
struct LibraryEdit: Codable, Equatable {
    enum Trash: Codable, Equatable { case move(Date), restore }
    var title: String?
    var trash: Trash?
    var document: Transcript?
    var baseDocumentVersion: Int?
    // Manual boundaries have to survive the transition from a recording
    // card to its first document. An absent key is the legacy machine path.
    var manual: Bool?

    func body(version: Int) throws -> Data {
        var payload: [String: Any] = ["version": version]
        if let title { payload["title"] = title }
        switch trash {
        case .move(let date): payload["trashedAt"] = date.timeIntervalSince1970
        case .restore: payload["trashedAt"] = NSNull()
        case nil: break
        }
        if let document {
            payload["document"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document))
            if manual == true { payload["edited"] = true }
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }
}

extension Cloud {
    func saveText(id: UUID, title: String, duration: Int, recordedAt: Double?, document: Transcript,
                  trashedAt: Date? = nil, edited: Bool = false, account: CloudAccount) async throws -> CloudEntry {
        struct Payload: Encodable {
            let title: String
            let duration: Int
            let recordedAt: Double?
            let document: Transcript
            let trashedAt: Double?
            let edited: Bool?
        }
        let payload = Payload(title: title, duration: duration, recordedAt: recordedAt,
                              document: document, trashedAt: trashedAt?.timeIntervalSince1970, edited: edited ? true : nil)
        return try await send("/api/v1/macos/library/\(id.uuidString.lowercased())", method: "PUT",
                              data: JSONEncoder().encode(payload), account: account)
    }

    func selectDictionary(_ dictionary: DictionarySync, account: CloudAccount?, legacy: TranscriptionDictionary) {
        guard let account else { dictionary.select(nil, legacy: legacy); return }
        dictionary.select(account.accountId, legacy: legacy) { [self] proposed in
            let path = "/api/v1/macos/dictionary"
            guard let proposed else { return try await send(path, account: account) }
            do {
                return try await send(path, method: "POST", data: JSONEncoder().encode(proposed), account: account)
            } catch let error as HTTPFailure where error.status == 409 {
                let latest: DictionaryRevision = try await send(path, account: account)
                throw DictionaryConflict(current: latest)
            }
        }
    }

    func preferences(for account: CloudAccount, initial: AccountPreferences) async throws -> AccountPreferences {
        let path = "/api/v1/macos/preferences"
        let key = "commonPreferences." + account.accountId
        let base = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(AccountPreferences.self, from: $0) }
        while true {
            try Task.checkCancellation()
            let remote: AccountPreferences = try await send(path, account: account)
            let merged = initial.overlay(on: remote, base: base)
            if remote == merged { return remote }
            do {
                return try await send(path, method: "PATCH", data: JSONEncoder().encode(merged), account: account)
            } catch let error as HTTPFailure where error.status == 409 {
                // A concurrent write changed the revision. Rebase local fields.
                continue
            }
        }
    }

    func patch(_ edit: LibraryEdit, id: String, version: Int, account: CloudAccount) async throws -> CloudDocument {
        // Old PUT responses left a -1 sentinel until the next download.
        var expected = version
        if expected < 0 { expected = try await document(id, account: account).entry.version }
        while true {
            try Task.checkCancellation()
            do {
                let _: CloudEntry = try await send("/api/v1/macos/library/\(id)", method: "PATCH",
                                                   data: edit.body(version: expected), account: account)
                return try await document(id, account: account)
            } catch let error as HTTPFailure where error.status == 409 {
                let current = try await document(id, account: account)
                // Never overwrite another editor's transcript after a stale
                // write. Keep both versions locally for explicit selection.
                if let text = edit.document, current.document != nil, text != current.document,
                   edit.baseDocumentVersion != (current.entry.documentVersion ?? current.entry.version) {
                    var metadata = edit
                    metadata.document = nil
                    if metadata.title == nil && metadata.trash == nil { return current }
                    return try await patch(metadata, id: id, version: current.entry.version, account: account)
                }
                expected = current.entry.version
            }
        }
    }
}

extension Library {
    // AppStorage exposes active settings as flat keys. Save each account's
    // draft before switching profiles so that changes made by B cannot be
    // interpreted as offline edits by A on the next sign-in.
    func selectPreferences(_ owner: String?) {
        let defaults = UserDefaults.standard
        let key = "commonPreferences.activeOwner"
        let next = owner ?? ""
        if let previous = defaults.string(forKey: key) {
            guard next != previous else { return }
            defaults.set(try? JSONEncoder().encode(AccountPreferences.local()),
                         forKey: "commonPreferences.draft." + previous)
            let draft = defaults.data(forKey: "commonPreferences.draft." + next)
                .flatMap { try? JSONDecoder().decode(AccountPreferences.self, from: $0) }
            if let draft { applyPreferences(draft) }
        } else if owner != nil {
            // Adopt existing device preferences on upgrade. Keep a separate
            // pre-sync copy for guest mode after the first logout.
            defaults.set(try? JSONEncoder().encode(AccountPreferences.local()), forKey: "commonPreferences.draft.")
        }
        defaults.set(next, forKey: key)
    }

    private func applyPreferences(_ local: AccountPreferences) {
        local.store()
        #if os(macOS)
        theme = AudioTheme(rawValue: local.theme) ?? .system
        textScale = AudioTextScale(rawValue: local.textSize) ?? .standard
        distinguishSpeakers = local.diarize
        #endif
    }

    func syncProfile(_ user: CloudAccount, automatic: Bool) async throws -> Bool {
        let initial = AccountPreferences.local()
        let dictionaryOK = await dictionary.sync(automatically: automatic)
        try Task.checkCancellation()
        guard account?.accessToken == user.accessToken else { throw CancellationError() }
        let saved = try await cloud.preferences(for: user, initial: initial)
        try Task.checkCancellation()
        guard account?.accessToken == user.accessToken else { throw CancellationError() }
        // Keep edits made while the network was busy pending for the next sync.
        let local = AccountPreferences.local().overlay(on: saved, base: initial)
        applyPreferences(local)
        UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: "commonPreferences." + user.accountId)
        return dictionaryOK
    }
}

#if os(iOS)
typealias SyncedRecording = Recording
#else
typealias SyncedRecording = Item
#endif

extension SyncedRecording {
    // Кнопка и свайп записывают одно действие вместе с локальным состоянием.
    // Синхронизация может начаться вручную намного позже или уже выполняться.
    // Сохраняем владельца до подтверждения, чтобы восстановление не потерялось
    // при смене режима, перезапуске или запоздалом ответе на перенос.
    mutating func setTrashDate(_ date: Date?, account: String?) {
        #if os(iOS)
        deletedAt = date
        #else
        if let date { moveToTrash(at: date) }
        else { trashedAt = nil; trashExpiresAt = nil }
        #endif

        guard let account else { return }
        if let date {
            // Включаем также записи своего профиля, ожидающие первого PUT.
            // Гостевой файл и отключённая копия остаются на устройстве.
            #if os(iOS)
            guard !suppressedCabinet.contains(account),
                  cabinet[account] != nil || (localText != nil && automaticSyncAccountID == account) else { return }
            #else
            guard links[account] != nil || includedInSync(for: account, automatic: true) else { return }
            #endif
            sharedTrashOwner = account
            enqueue(account) { $0.trash = .move(date) }
        } else if sharedTrashOwner == account {
            // У старой локальной корзины владельца нет. Не посылаем от её
            // имени восстановление записи, удалённой на другом устройстве.
            enqueue(account) { $0.trash = .restore }
        }
    }

    mutating func beginUpload(owner: String) {
        unconfirmedUploadOwner = owner
        #if os(iOS)
        if automaticSyncAccountID == nil { automaticSyncAccountID = owner }
        #else
        if sourceAccountID == nil { sourceAccountID = owner }
        #endif
    }

    mutating func enqueue(_ owner: String?, _ update: (inout LibraryEdit) -> Void) {
        guard let owner else { return }
        var changes = pendingEdits ?? [:]
        var edit = changes[owner] ?? LibraryEdit()
        update(&edit)
        changes[owner] = edit
        pendingEdits = changes
    }

    mutating func reconcileMetadata(_ entry: CloudEntry, owner: String) {
        // A missing documentVersion identifies legacy metadata. Older servers
        // can't represent shared trash, so do not restore a local-only item.
        if unconfirmedUploadOwner == owner { unconfirmedUploadOwner = nil }
        guard entry.documentVersion != nil else { return }
        let pending = pendingEdits?[owner]
        if pending?.title == nil { title = entry.title }
        guard pending?.trash == nil else { return }
        if let date = entry.trashedAt {
            sharedTrashOwner = owner
            #if os(iOS)
            deletedAt = Date(timeIntervalSince1970: date)
            #else
            moveToTrash(at: Date(timeIntervalSince1970: date))
            #endif
        } else if sharedTrashOwner == owner {
            sharedTrashOwner = nil
            #if os(iOS)
            deletedAt = nil
            #else
            trashedAt = nil
            trashExpiresAt = nil
            #endif
        }
    }

    // Clear only the sent fields. If the user renamed, restored or transcribed
    // this recording again while awaiting the server, the new value must stay.
    mutating func acknowledge(_ sent: LibraryEdit, owner: String) {
        guard var current = pendingEdits?[owner] else { return }
        if current.title == sent.title { current.title = nil }
        if current.trash == sent.trash { current.trash = nil }
        if current.document == sent.document {
            current.document = nil
            current.baseDocumentVersion = nil
            current.manual = nil
        }
        pendingEdits?[owner] = current == LibraryEdit() ? nil : current
    }
}
