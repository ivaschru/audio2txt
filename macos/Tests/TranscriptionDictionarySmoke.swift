import Foundation

@main
struct TranscriptionDictionarySmoke {
    @MainActor static func main() async throws {
        let terms = TranscriptionDictionary(hints: "Фиппо\nFippo\n ФИППО \nметка: тест",
                                            spelling: "фипо = Fippo\nFippo = продукт\nпул реквест → pull request")
        precondition(terms.hotwords == "фиппо\nfippo\nметка тест")
        let empty = try TranscriptionDictionary.empty.cloudStartBody()
        let body = try terms.cloudStartBody()!
        let request = try JSONDecoder().decode([String: TranscriptionDictionary].self, from: body)
        precondition(empty == nil && request == ["dictionary": terms])

        // Recreate a word from a real dictation and a phrase spanning chunks.
        // Never feed replacement text back through the same set of rules.
        let words = Transcript(speakers: [:], cues: [
            .init(start: 0, end: 1000, speaker: "a", text: "Поставь задачу ФИПО. Пул"),
            .init(start: 1000, end: 2000, speaker: "a", text: "реквест, пул"),
            .init(start: 2000, end: 3000, speaker: "b", text: "реквест. Фипотест.")
        ])
        let result = terms.apply(to: words, distinguishSpeakers: true)
        precondition(result.cues.map(\.text).joined(separator: " ") == "Поставь задачу Fippo. pull request, пул реквест. Фипотест.")
        precondition(result.cues.first?.speaker == "a" && result.cues.last?.speaker == "b")
        let unlabeled = Transcript(speakers: [:], cues: [
            .init(start: 1, end: 2, speaker: nil, text: "пул"),
            .init(start: 2, end: 3, speaker: nil, text: "реквест")
        ])
        precondition(terms.apply(to: unlabeled, distinguishSpeakers: true) == unlabeled)
        precondition(terms.apply(to: unlabeled, distinguishSpeakers: false).cues.first?.text == "pull request")

        // A guest dictionary migrates only once. Simulate an offline edit
        // concurrent with a deletion, then a stale POST and a second device.
        let suite = "dictionary-smoke." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let device = DictionarySync(defaults: defaults)
        device.select(nil, legacy: .init(hints: "old", spelling: ""))
        var server = DictionaryRevision(.empty, revision: 0)
        var conflict = false
        let exchange: DictionarySync.Transfer = { value in
            guard let value else { return server }
            if conflict {
                conflict = false
                server = .init(.init(hints: "remote", spelling: ""), revision: 2)
                throw DictionaryConflict(current: server)
            }
            precondition(value.revision == server.revision)
            server = .init(value.value, revision: server.revision + 1)
            return server
        }
        device.select("a", transfer: exchange)
        let first = await device.sync()
        precondition(first && server.hints == "old")
        device.hints = "old\nlocal"
        conflict = true
        let second = await device.sync()
        precondition(second && server.hints == "remote\nlocal" && server.revision == 3)
        device.select(nil)
        device.select("b")
        precondition(device.value.isEmpty)
        let restored = DictionarySync(defaults: defaults)
        restored.select("a", transfer: exchange)
        precondition(restored.value == server.value)
        server = .init(.empty, revision: 4)
        let cleared = await restored.sync()
        precondition(cleared && restored.value.isEmpty)
        restored.forget("a")
        print("Dictionary smoke passed")
    }
}
