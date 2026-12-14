import Foundation

struct DictationDictionary {
    static let hintsKey = "dictationHints"
    static let spellingKey = "dictationSpelling"

    let hints: String
    let spelling: String

    init(defaults: UserDefaults = .standard) {
        self.init(hints: defaults.string(forKey: Self.hintsKey) ?? "",
                  spelling: defaults.string(forKey: Self.spellingKey) ?? "")
    }

    init(hints: String, spelling: String) {
        self.hints = hints
        self.spelling = spelling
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

    func apply(to transcript: Transcript) -> Transcript {
        let pairs = spelling.split(whereSeparator: \.isNewline).enumerated().compactMap { index, line
            -> (index: Int, source: String, target: String)? in
            guard let separator = line.firstIndex(where: { $0 == "=" || $0 == "→" }) else { return nil }
            let source = line[..<separator].split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let target = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !source.isEmpty, !target.isEmpty else { return nil }
            return (index, source, target)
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
        let text = transcript.cues.map(\.text).joined(separator: " ")
        let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return transcript }
        // Replace from right to left within the original text. Then map
        // only the surviving cue boundaries back to their original times.
        let changes: [(range: NSRange, target: String)] = matches.compactMap { match in
            guard let group = (1..<match.numberOfRanges).first(where: { match.range(at: $0).location != NSNotFound })
            else { return nil }
            return (match.range, pairs[group - 1].target)
        }
        let output = NSMutableString(string: text)
        for change in changes.reversed() { output.replaceCharacters(in: change.range, with: change.target) }

        let cues = transcript.cues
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
            result.append(.init(start: cues[firstCue].start, end: cue.end, speaker: cues[firstCue].speaker,
                                text: output.substring(with: NSRange(location: firstCharacter,
                                                                    length: end - firstCharacter))))
            firstCue = index + 1
            firstCharacter = end + 1
            boundary += 1
        }
        return Transcript(speakers: transcript.speakers, cues: result)
    }
}
