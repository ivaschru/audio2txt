import Foundation

// The API has no stable cue IDs. Only compare fields at a given position if
// the entire timeline still identifies the same unique intervals. Splitting,
// merging and ambiguous overlapping intervals require an explicit comparison.
extension Transcript {
    var editable: Self {
        Self(speakers: speakers, cues: joinedCues).withCabinetVersion(1)
    }

    func matches(_ other: Self?) -> Bool {
        speakers == other?.speakers && cues == other?.cues
    }

    static func clean(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // Match documents.validate. Leave the text being typed untouched until
    // submission so spaces and the caret survive intermediate keystrokes.
    var submitted: Self {
        Self(speakers: speakers.mapValues(Self.clean), cues: cues.map {
            Cue(start: $0.start, end: $0.end, speaker: $0.speaker, text: Self.clean($0.text))
        })
    }

    var emptyIndex: Int? { cues.firstIndex { $0.text.allSatisfy(\.isWhitespace) } }

    func replacing(_ index: Int, with cue: Cue) -> Self {
        var rows = cues
        rows[index] = cue
        return Self(speakers: speakers, cues: rows).withCabinetVersion(1)
    }

    func split(_ index: Int, at offset: Int) throws -> Self {
        let row = cues[index]
        let left = row.text.prefix(offset).trimmingCharacters(in: .whitespacesAndNewlines)
        let right = row.text.dropFirst(offset).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !left.isEmpty, !right.isEmpty else {
            throw AppError.message("Поставьте курсор внутри реплики.")
        }
        guard cues.count < 20_000 else { throw AppError.message("В расшифровке уже 20 000 реплик.") }
        // Recognition has no word timings here. Estimate the cut by character
        // count, preserving order even if another speaker starts mid-sentence.
        let fraction = Double(offset) / Double(row.text.count)
        let cut = min(row.start + Int((Double(row.end - row.start) * fraction).rounded()),
                      index + 1 < cues.count ? cues[index + 1].start : row.end)
        guard cut > row.start && cut < row.end else {
            throw AppError.message("Для разделения уточните время реплики.")
        }
        var rows = cues
        rows.replaceSubrange(index...index, with: [
            Cue(start: row.start, end: cut, speaker: row.speaker, text: left),
            Cue(start: cut, end: row.end, speaker: row.speaker, text: right)
        ])
        return Self(speakers: speakers, cues: rows).withCabinetVersion(1)
    }

    func joiningNext(_ index: Int) -> Self {
        var rows = cues
        let current = rows[index], next = rows.remove(at: index + 1)
        rows[index] = Cue(start: current.start, end: max(current.end, next.end),
                          speaker: current.speaker, text: Self.clean(current.text + " " + next.text))
        return Self(speakers: speakers, cues: rows).withCabinetVersion(1)
    }

    func mergingSpeakers(_ sources: Set<String>, into target: String) -> Self {
        let removed = sources.subtracting([target])
        let rows = cues.map { row in
            guard let id = row.speaker, removed.contains(id) else { return row }
            return Cue(start: row.start, end: row.end, speaker: target, text: row.text)
        }
        return Self(speakers: speakers.filter { !removed.contains($0.key) }, cues: rows).withCabinetVersion(1)
    }

    func retimed(_ index: Int, from: String, to: String, duration: Int) throws -> Self {
        let preceding = index == 0 ? 0 : cues[index - 1].start
        let following = index + 1 == cues.count ? duration : cues[index + 1].start
        guard let start = Self.milliseconds(from), let end = Self.milliseconds(to),
              preceding <= start, start <= following, start < end, end <= duration else {
            throw AppError.message("Проверьте порядок реплик и время в пределах записи. Формат ЧЧ:ММ:СС.мс.")
        }
        let row = cues[index]
        return replacing(index, with: Cue(start: start, end: end, speaker: row.speaker, text: row.text))
    }

    static func timestamp(_ ms: Int) -> String {
        String(format: "%02d:%02d:%02d.%03d", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
    }

    static func milliseconds(_ value: String) -> Int? {
        let parts = value.replacingOccurrences(of: ",", with: ".").split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        let time = parts[0].split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(time.count), time.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) }),
              let minutes = Int(time[time.count - 2]), let seconds = Int(time[time.count - 1]),
              minutes < 60, seconds < 60, let hours = Int(time.count == 3 ? time[0] : "0") else { return nil }
        let digits = parts.count == 1 ? "0" : String(parts[1])
        guard (1...3).contains(digits.count), digits.allSatisfy(\.isNumber),
              let ms = Int(digits.padding(toLength: 3, withPad: "0", startingAt: 0)) else { return nil }
        return ((hours * 60 + minutes) * 60 + seconds) * 1000 + ms
    }

    struct Merge {
        let text: Transcript
        // nil means compare the whole document. An empty list is a clean merge.
        let conflicts: [Int]?
    }

    static func merge(base: Self, local: Self, remote: Self) -> Merge {
        let ambiguous = Merge(text: local, conflicts: nil)
        if base.matches(remote) || local.matches(remote) { return Merge(text: local, conflicts: []) }
        if base.matches(local) { return Merge(text: remote, conflicts: []) }
        guard base.cues.count == local.cues.count, local.cues.count == remote.cues.count else { return ambiguous }
        var names = remote.speakers
        for key in Set(base.speakers.keys).union(local.speakers.keys) {
            let before = base.speakers[key], ours = local.speakers[key], theirs = remote.speakers[key]
            guard ours != before else { continue }
            guard theirs == before || ours == theirs else { return ambiguous }
            names[key] = ours
        }
        var rows = local.cues, conflicts = [Int](), intervals = Set<[Int]>()
        for i in rows.indices {
            let old = base.cues[i], our = rows[i], their = remote.cues[i]
            guard intervals.insert([old.start, old.end]).inserted,
                  our.start == old.start, our.end == old.end,
                  their.start == old.start, their.end == old.end else { return ambiguous }
            if our != old && their != old && our != their {
                conflicts.append(i)
            } else if our == old { rows[i] = their }
            // A speaker merged away on one side could still be assigned by
            // the other. Don't produce an invalid speaker reference.
            if let id = rows[i].speaker, names[id] == nil { return ambiguous }
            if let id = their.speaker, names[id] == nil, conflicts.last == i { return ambiguous }
        }
        return Merge(text: Self(speakers: names, cues: rows).withCabinetVersion(1), conflicts: conflicts)
    }
}

// These snapshots are local recovery data. Never encode them into a network
// document. They use the displayed boundaries, including any manual splits.
struct TranscriptHistory: Codable {
    var original: Transcript?
    var previous: Transcript?
    var preview: Transcript?
    var conflict: Bool?
    var disputed: [Int]?
    var reviewedLegacy: Bool?
}

extension Item {
    func cachedDocument(_ owner: String) -> Transcript? {
        let version = detachedCabinetVersions?[owner] ?? links[owner]?.documentVersion ?? links[owner]?.version
        return cabinetTexts[owner]?.withCabinetVersion(version)
    }

    // The empty key belongs solely to unlinked, on-device recordings.
    // Never show the cached text or outbox of a different signed-in account.
    func editorKey(_ account: String?) -> String {
        guard let owner = account ?? accountScope ?? sourceAccountID,
              links[owner] != nil || cabinetTexts[owner] != nil || unconfirmedUploadOwner == owner else { return "" }
        return owner
    }

    var deviceText: Transcript? { localText?.withCabinetVersion(localEdited == true ? 1 : 0) }

    func workingText(_ key: String) -> Transcript? {
        if let edit = pendingEdits?[key], let text = edit.document {
            return text.withCabinetVersion(edit.manual == true ? 1 : 0)
        }
        return cachedDocument(key) ?? deviceText
    }

    func history(_ key: String) -> TranscriptHistory {
        histories?[key] ?? TranscriptHistory()
    }

    mutating func putHistory(_ value: TranscriptHistory, _ key: String) {
        if histories == nil { histories = [:] }
        histories?[key] = value
    }

    // A split, join or speaker merge can invalidate the remote cue indexes
    // that the comparison sheet refers to. Fall back to full documents.
    private func requiresFullComparison(_ history: TranscriptHistory, old: Transcript?, new: Transcript) -> Bool {
        guard history.disputed != nil, let old else { return false }
        return old.cues.count != new.cues.count || old.speakers != new.speakers ||
            zip(old.cues, new.cues).contains { $0.start != $1.start || $0.end != $1.end }
    }

    mutating func writeText(_ text: Transcript, key: String) {
        var history = history(key)
        let old = workingText(key)
        // The first edit on an upgraded library must not hide a different
        // result from the former “На Mac” tab before it has been compared.
        if let legacy = legacyAlternative(key) {
            history.previous = legacy
            history.reviewedLegacy = false
        }
        if requiresFullComparison(history, old: old, new: text) { history.disputed = nil }
        if history.original == nil, let old, cachedDocument(key) == nil || links[key]?.documentVersion == 0 {
            history.original = old.editable
        }
        putHistory(history, key)
        if key.isEmpty {
            localText = text
            localEdited = true
        } else if links[key] == nil && unconfirmedUploadOwner != key {
            cabinetTexts[key] = text
            if detachedCabinetVersions == nil { detachedCabinetVersions = [:] }
            detachedCabinetVersions?[key] = 1
        } else {
            let remote = links[key]
            enqueue(key) {
                $0.document = text.withCabinetVersion(0)
                $0.manual = true
                $0.baseDocumentVersion = remote?.hasTranscript == false ? -1 : remote?.documentVersion ?? remote?.version
            }
        }
    }

    // A recognition job can finish after edits or another sync. Compare at
    // completion against the current item instead of its pre-job snapshot.
    mutating func offerRecognition(_ result: Transcript, key: String) {
        guard let current = workingText(key) else {
            localText = result
            localEdited = nil
            if let remote = links[key] {
                enqueue(key) {
                    $0.document = result
                    $0.baseDocumentVersion = remote.hasTranscript == false ? -1 : remote.documentVersion ?? remote.version
                }
            }
            return
        }
        let candidate = result.editable
        if !current.editable.matches(candidate) {
            var h = history(key)
            h.preview = candidate
            putHistory(h, key)
        }
    }
}
