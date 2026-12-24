import Foundation
import Observation

// Every document carries the revision of the server copy used for editing.
// Retain that copy as well as local edits, including across offline launches.
struct DictionaryRevision: Codable, Equatable {
    let revision: Int
    let spelling: String
    let builtinsEnabled: Bool

    init(_ dictionary: TranscriptionDictionary, revision: Int) {
        self.revision = revision
        spelling = dictionary.spelling
        builtinsEnabled = dictionary.builtinsEnabled
    }

    // The API places the revision next to the dictionary fields. Reuse
    // the same migration as local drafts when reading an older response.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(TranscriptionDictionary(from: decoder), revision: fields.decode(Int.self, forKey: .revision))
    }

    var value: TranscriptionDictionary {
        .init(spelling: spelling, builtinsEnabled: builtinsEnabled)
    }
}

struct DictionaryConflict: Error {
    let current: DictionaryRevision
}

extension TranscriptionDictionary {
    // A one-sided edit is authoritative, including clearing a whole field.
    // On concurrent edits keep server order and append local additions.
    // A base line missing on either side was deleted and must not reappear.
    func merged(with remote: Self, base: Self) -> Self {
        func merge(_ local: String, _ server: String, _ original: String) -> String {
            if local == original || local == server { return server }
            if server == original { return local }
            func lines(_ field: String) -> [String] {
                field.split(whereSeparator: \.isNewline).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }.filter { !$0.isEmpty }
            }
            let old = Set(lines(original))
            let mine = lines(local)
            let localSet = Set(mine)
            var seen = Set<String>()
            let kept = lines(server).filter { !old.contains($0) || localSet.contains($0) }
            return (kept + mine.filter { !old.contains($0) }).filter { seen.insert($0).inserted }
                .joined(separator: "\n")
        }
        // Resolve the switch independently of the two text fields. On first
        // sync the base is enabled, so either side's opt-out survives. Later
        // either side can re-enable it relative to the shared revision.
        return Self(spelling: merge(spelling, remote.spelling, base.spelling),
                    builtinsEnabled: builtinsEnabled == base.builtinsEnabled ? remote.builtinsEnabled : builtinsEnabled)
    }
}

@MainActor @Observable
final class DictionarySync {
    // nil reads the current server version. A write returns its saved version
    // or throws DictionaryConflict with the latest document for a fresh merge.
    typealias Transfer = @MainActor (DictionaryRevision?) async throws -> DictionaryRevision
    private struct Snapshot: Codable {
        var local: TranscriptionDictionary
        var base: DictionaryRevision?
    }

    private let defaults: UserDefaults
    private var owner: String?
    // The starter line belongs to the common base, so an untouched
    // guest or new device cannot add it back to a customized account.
    private static let initial = TranscriptionDictionary.empty.forEditing
    private var snapshot = Snapshot(local: initial)
    private var transfer: Transfer?
    private var delayed: Task<Void, Never>?
    private var active: Task<Bool, Never>?
    private var automatic = false
    private(set) var status = ""

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Удаляем старые подсказки у всех сохранённых аккаунтов, в том
        // числе у тех, которые сейчас не активны. Ревизии и локальные
        // правки сохраняем отдельно, чтобы не потерять офлайн-изменения.
        defaults.removeObject(forKey: "dictationHints")
        for (key, value) in defaults.dictionaryRepresentation()
        where key.hasPrefix("transcriptionDictionary.account.") || key == "transcriptionDictionary.guest" {
            guard let data = value as? Data,
                  var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            var changed = false
            for part in ["local", "base"] {
                if var dictionary = fields[part] as? [String: Any],
                   dictionary.removeValue(forKey: "hints") != nil {
                    fields[part] = dictionary
                    changed = true
                }
            }
            if changed, let clean = try? JSONSerialization.data(withJSONObject: fields) {
                defaults.set(clean, forKey: key)
            }
        }
    }

    var value: TranscriptionDictionary { snapshot.local }
    var spelling: String {
        get { value.spelling }
        set { edit(.init(spelling: newValue, builtinsEnabled: value.builtinsEnabled)) }
    }

    private func key(_ id: String?) -> String {
        "transcriptionDictionary." + (id.map { "account." + $0 } ?? "guest")
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(snapshot), forKey: key(owner))
    }

    func select(_ id: String?, legacy: TranscriptionDictionary = .empty, transfer: Transfer? = nil) {
        delayed?.cancel()
        active?.cancel()
        active = nil
        automatic = false
        self.transfer = transfer
        owner = id
        status = ""
        func load(_ id: String?) -> Snapshot? {
            guard let data = defaults.data(forKey: key(id)) else { return nil }
            return try? JSONDecoder().decode(Snapshot.self, from: data)
        }
        // A guest dictionary migrates to the first signed-in account once.
        // On logout the next guest must never inherit the previous account.
        let guest = (load(nil)?.local ?? legacy).forEditing
        snapshot = load(id) ?? Snapshot(local: Self.initial)
        snapshot.local = guest.merged(with: snapshot.local.forEditing, base: Self.initial)
        save()
        if id != nil { defaults.set(try? JSONEncoder().encode(Snapshot(local: Self.initial)), forKey: key(nil)) }
    }

    func forget(_ id: String) {
        if owner == id { select(nil) }
        defaults.removeObject(forKey: key(id))
    }

    func setAutomatic(_ enabled: Bool) {
        automatic = enabled
        if !enabled {
            delayed?.cancel()
            active?.cancel()
            active = nil
            status = ""
        }
    }

    private func edit(_ next: TranscriptionDictionary) {
        snapshot.local = next
        save()
        status = ""
        guard automatic else { return }
        // Never start one network request per keystroke. A pending local
        // change survives suspension and joins the next normal text sync.
        delayed?.cancel()
        delayed = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            await self?.sync(automatically: true)
        }
    }

    @discardableResult
    func sync(automatically: Bool = false) async -> Bool {
        guard let transfer, !automatically || automatic else { return false }
        if let active { return await active.value }
        let work = Task {
            defer { if !Task.isCancelled { self.active = nil } }
            do {
                try Task.checkCancellation()
                status = "Синхронизация словаря…"
                var remote = try await transfer(nil)
                while true {
                    try Task.checkCancellation()
                    let local = value
                    // Merge all three versions in the editor's representation.
                    // Compare against the actual wire value so the first sync
                    // also retires the old server-side switch.
                    let base = snapshot.base?.value.forEditing ?? Self.initial
                    let merged = local.merged(with: remote.value.forEditing, base: base)
                    if merged == remote.value {
                        snapshot = Snapshot(local: merged, base: remote)
                        break
                    }
                    do {
                        let saved = try await transfer(.init(merged, revision: remote.revision))
                        try Task.checkCancellation()
                        // The user can keep typing while the POST is in flight.
                        // Preserve these edits against the acknowledged revision.
                        let acknowledged = saved.value.forEditing
                        snapshot = Snapshot(local: value.merged(with: acknowledged, base: local), base: saved)
                        save()
                        if value == acknowledged { break }
                        remote = saved
                    } catch let conflict as DictionaryConflict {
                        remote = conflict.current
                    }
                }
                save()
                status = "Словарь синхронизирован."
                return true
            } catch {
                if !Task.isCancelled {
                    status = "Словарь сохранён на устройстве. Синхронизация не удалась."
                }
                return false
            }
        }
        active = work
        return await work.value
    }
}
