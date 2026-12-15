import Foundation

// One immutable snapshot follows each job through decoding and final spelling.
// The two platforms retain their existing settings keys, including upgrades.
struct TranscriptionDictionary: Codable, Sendable, Equatable {
    let hints: String
    let spelling: String
    let builtinsEnabled: Bool

    init(hints: String, spelling: String, builtinsEnabled: Bool = true) {
        self.hints = hints
        self.spelling = spelling
        self.builtinsEnabled = builtinsEnabled
    }

    // Both the local draft and its last synced revision can predate the
    // switch. A missing flag must preserve all existing personal entries.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(hints: try fields.decode(String.self, forKey: .hints),
                  spelling: try fields.decode(String.self, forKey: .spelling),
                  builtinsEnabled: try fields.decodeIfPresent(Bool.self, forKey: .builtinsEnabled) ?? true)
    }

    #if os(iOS)
    static let hintsKey = "dictationHints"
    static let spellingKey = "dictationSpelling"

    static var legacy: Self {
        Self(hints: UserDefaults.standard.string(forKey: hintsKey) ?? "",
             spelling: UserDefaults.standard.string(forKey: spellingKey) ?? "")
    }
    #endif

    static let empty = Self(hints: "", spelling: "")

    // The old switch still travels on the wire, including in snapshots of
    // already authorized jobs. Convert only the editable dictionary on Mac.
    // Once converted, deleting the last line must leave an empty dictionary
    // both locally and on the server, which also understands the old switch.
    var forEditing: Self {
        #if os(macOS)
        return Self(hints: hints, spelling: effectiveSpelling, builtinsEnabled: false)
        #else
        return self
        #endif
    }

    // Use the matcher's own syntax when upgrading. Preserve a personal rule
    // verbatim, including its capitalization and choice of separator.
    var effectiveSpelling: String {
        guard builtinsEnabled else { return spelling }
        if spelling.split(whereSeparator: \.isNewline).contains(where: {
            Self.rule($0)?.source.lowercased() == "фипо"
        }) { return spelling }
        let builtin = "фипо = Fippo"
        return spelling.isEmpty ? builtin : spelling + "\n" + builtin
    }

    private static func rule(_ line: Substring) -> (source: String, target: String)? {
        guard let separator = line.firstIndex(where: { $0 == "=" || $0 == "→" }) else { return nil }
        let source = line[..<separator].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let target = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        guard !source.isEmpty, !target.isEmpty else { return nil }
        return (source, target)
    }

    func cloudStartBody() throws -> Data {
        // A missing snapshot falls back to the account dictionary, which
        // may differ when sync is off. Send even empty personal fields and
        // the explicit switch so that deletion also works in the cloud.
        try JSONEncoder().encode(["dictionary": self])
    }

    var hotwords: String {
        // A colon is Sherpa's score separator. Each saved line is plain
        // text instead, with one shared recognition weight in the engine.
        let plain = hints.lowercased().replacingOccurrences(of: ":", with: " ")
            .replacingOccurrences(of: "\0", with: " ")
        var seen = Set<String>()
        return plain.split(whereSeparator: \.isNewline).compactMap { line in
            let phrase = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return !phrase.isEmpty && seen.insert(phrase).inserted ? phrase : nil
        }.joined(separator: "\n")
    }

    func apply(to transcript: Transcript, distinguishSpeakers: Bool) -> Transcript {
        let pairs = effectiveSpelling.split(whereSeparator: \.isNewline).enumerated().compactMap { index, line
            -> (index: Int, source: String, target: String)? in
            guard let rule = Self.rule(line) else { return nil }
            return (index, rule.source, rule.target)
        }.sorted { lhs, rhs in
            lhs.source.count == rhs.source.count ? lhs.index < rhs.index : lhs.source.count > rhs.source.count
        }
        guard !pairs.isEmpty, !transcript.cues.isEmpty else { return transcript }
        let alternatives = pairs.map { pair in
            "(" + pair.source.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"\s+"#) + ")"
        }.joined(separator: "|")
        let word = #"[\p{L}\p{M}\p{N}_]"#
        guard let pattern = try? NSRegularExpression(pattern: "(?<!\(word))(?:\(alternatives))(?!\(word))",
                                                      options: .caseInsensitive) else { return transcript }
        // Match against adjacent fragments of one speaker. A boundary between
        // voices is never whitespace: even a longer rule must stop there.
        let cues = transcript.cues
        var result: [Transcript.Cue] = []
        let targets = pairs.map(\.target)
        var first = 0
        for index in cues.indices {
            let next = index + 1
            // Two unassigned cues can be different voices. Only a job
            // without diarization treats unlabelled cues as one stream.
            if next < cues.count, cues[index].speaker == cues[next].speaker,
               !distinguishSpeakers || cues[index].speaker?.isEmpty == false { continue }
            result += replace(in: Array(cues[first...index]), pattern: pattern, targets: targets)
            first = next
        }
        return Transcript(speakers: transcript.speakers, cues: result)
    }

    private func replace(in cues: [Transcript.Cue], pattern: NSRegularExpression,
                         targets: [String]) -> [Transcript.Cue] {
        let text = cues.map(\.text).joined(separator: " ")
        let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return cues }
        // Replace from right to left within the original text. Then map
        // only the surviving cue boundaries back to their original times.
        let changes: [(range: NSRange, target: String)] = matches.compactMap { match in
            guard let group = (1..<match.numberOfRanges).first(where: { match.range(at: $0).location != NSNotFound })
            else { return nil }
            let target = targets[group - 1]
            // A phrase already in the desired spelling keeps every timestamp.
            if (text as NSString).substring(with: match.range) == target { return nil }
            return (match.range, target)
        }
        guard !changes.isEmpty else { return cues }
        let output = NSMutableString(string: text)
        for change in changes.reversed() { output.replaceCharacters(in: change.range, with: change.target) }

        var result: [Transcript.Cue] = []
        var boundary = 0, delta = 0, nextChange = 0, firstCue = 0, firstCharacter = 0
        for (index, cue) in cues.enumerated() {
            boundary += cue.text.utf16.count
            while nextChange < changes.count, NSMaxRange(changes[nextChange].range) <= boundary {
                let change = changes[nextChange]
                delta += change.target.utf16.count - change.range.length
                nextChange += 1
            }
            if nextChange < changes.count, changes[nextChange].range.location <= boundary {
                // A phrase crosses this separator. Keep the whole phrase
                // together under the combined time range of its cues.
                boundary += 1
                continue
            }
            let end = boundary + delta
            let lastTime = cues[firstCue...index].reduce(cue.end) { max($0, $1.end) }
            result.append(.init(start: cues[firstCue].start, end: lastTime, speaker: cues[firstCue].speaker,
                                text: output.substring(with: NSRange(location: firstCharacter,
                                                                    length: end - firstCharacter))))
            firstCue = index + 1
            firstCharacter = end + 1
            boundary += 1
        }
        return result
    }
}
