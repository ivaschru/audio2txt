import Foundation

@main
struct TranscriptionDictionarySmoke {
    // The short preposition can have no speaker even though its neighbors
    // both carry the same, only speaker in the recording. Keep source cues
    // intact, including when a previously synced machine transcript is read.
    static func checkReadingParagraphs() {
        func phrase(_ word: String = "в", left: String = "Поставь задачу",
                    start: Int = 3560, end: Int = 3600, right: Int = 4160,
                    speaker: String? = "a") -> Transcript {
            Transcript(speakers: ["a": "Имя", "b": "Имя"], cues: [
                .init(start: 1680, end: 2960, speaker: "a", text: left),
                .init(start: start, end: end, speaker: nil, text: word),
                .init(start: right, end: right + 600, speaker: speaker, text: "Fippo.")
            ])
        }
        let sample = phrase()
        let joined = Transcript.Cue(start: 1680, end: 4760, speaker: "a", text: "Поставь задачу в Fippo.")
        precondition(sample.joinedCues == [joined])
        // После объединения фраз таймкоды относятся к целой реплике.
        // В ручной разбивке прежний зазор между фрагментами сохраняется.
        precondition(sample.joinedCues.playingIndex(at: 3) == 0)
        precondition(sample.withCabinetVersion(1).joinedCues.playingIndex(at: 3) == nil)
        let rows = [joined, Transcript.Cue(start: 4001, end: 4400, speaker: "b", text: "Да")]
        precondition(rows.playingIndex(at: 4.001) == 1)
        precondition(rows.playingIndex(at: 4.4) == 0)
        precondition(rows.playingIndex(at: 4.76) == nil)
        precondition(rows.playingIndex(at: 1.68) == 0)
        precondition(rows.playingIndex(at: nil) == nil)
        precondition(sample.withCabinetVersion(0).joinedCues == [joined])
        precondition(sample.readingParagraphs.flatMap(\.cues) == sample.cues)
        precondition(phrase(" ЧЕРЕЗ ", right: 5960).readingParagraphs.map(\.text) == ["Поставь задачу ЧЕРЕЗ Fippo."])
        // 40 мс между фрагментами одного участника в середине диалога.
        // Первый и третий ID сравниваются даже при совпадении имён.
        let parts: [Transcript.Cue] = [
            .init(start: 0, end: 1000, speaker: "b", text: "Пример?"),
            .init(start: 2830560, end: 2845380, speaker: "a", text: "Слово как"),
            .init(start: 2845500, end: 2845540, speaker: nil, text: "бы"),
            .init(start: 2845940, end: 2890340, speaker: "a", text: "пропало.")
        ]
        let call = Transcript(speakers: sample.speakers, cues: parts)
        precondition(call.joinedCues == [parts[0], .init(start: 2830560, end: 2890340,
                                                         speaker: "a", text: "Слово как бы пропало.")])
        precondition(call.readingParagraphs.flatMap(\.cues) == parts)
        precondition(call.withCabinetVersion(1).joinedCues == parts)
        for answer in ["Да", "нет", "Угу,", "Что?"] {
            let reply = phrase(answer, start: 3080, end: 3120)
            precondition(reply.joinedCues == reply.cues)
        }
        let two = phrase("как бы", start: 3080, end: 3240, right: 3400)
        precondition(two.joinedCues.count == 1)
        let amount = phrase("000", left: "Всего 18")
        precondition(amount.joinedCues.map(\.text) == ["Всего 18 000 Fippo."])
        for reply in [phrase("Давай тогда.", start: 3080, end: 3240, right: 3400),
                      phrase("два слова", start: 3080, end: 3240)] {
            precondition(reply.joinedCues == reply.cues)
        }
        let stop = phrase("бы.", left: "Как", start: 3080, end: 3120)
        precondition(stop.joinedCues.map(\.text) == ["Как бы.", "Fippo."])
        let nested = Transcript(speakers: sample.speakers,
            cues: [.init(start: 0, end: 3090, speaker: "b", text: "Другая речь")] + two.cues)
        precondition(nested.joinedCues == nested.cues)
        var dialogue = sample.cues
        dialogue.append(.init(start: 5000, end: 6000, speaker: "b", text: "Да."))
        for separate in [sample.withCabinetVersion(1), phrase("да"), phrase("в том"), phrase("в."),
                         phrase(left: "«Поставь задачу!»"), phrase(start: 2959), phrase(end: 4161),
                         phrase(right: 5961), phrase(speaker: "b"), phrase(speaker: nil),
                         Transcript(speakers: sample.speakers, cues: dialogue)] {
            precondition(separate.joinedCues == separate.cues)
            precondition(separate.readingParagraphs.count == separate.cues.count)
        }
    }

    @MainActor static func main() async throws {
        let queued = Data(#"[{"title":"hints","cloudStarts":{"a":{"job":"1","dictionary":{"hints":"имя","spelling":"a=b"}}}}]"#.utf8)
        let migration = try TranscriptionDictionary.removingLegacyHints(from: queued)
        let cleanedIndex = migration!
        let expected = Data(#"[{"title":"hints","cloudStarts":{"a":{"job":"1","dictionary":{"spelling":"a=b"}}}}]"#.utf8)
        let rows = try JSONSerialization.jsonObject(with: cleanedIndex) as! NSArray
        let expectedRows = try JSONSerialization.jsonObject(with: expected) as! NSArray
        precondition(rows == expectedRows)
        let again = try TranscriptionDictionary.removingLegacyHints(from: cleanedIndex)
        precondition(again == nil)
        checkReadingParagraphs()
        let terms = TranscriptionDictionary(spelling: "фипо = Fippo\nFippo = продукт\nпул реквест → pull request")
        let disabled = TranscriptionDictionary(spelling: "", builtinsEnabled: false)
        let initial = TranscriptionDictionary(spelling: "фипо = Fippo", builtinsEnabled: false)
        precondition(TranscriptionDictionary.empty.forEditing == initial)
        precondition(disabled.forEditing == disabled)
        for personal in ["фипо=Fippo", " ФИПО → Моё ", "x = y\nФипо = Другое"] {
            let upgraded = TranscriptionDictionary(spelling: personal).forEditing
            precondition(upgraded.spelling == personal && !upgraded.builtinsEnabled)
            precondition(upgraded.forEditing == upgraded)
        }
        precondition(TranscriptionDictionary(spelling: "в фипо = в приложении").forEditing.spelling
                     == "в фипо = в приложении\nфипо = Fippo")
        // Check the actual wire keys: a round trip alone would mask an
        // omitted true via the backwards-compatible decoder.
        for value in [terms, .empty, initial, disabled] {
            let body = try value.cloudStartBody()
            let request = try JSONSerialization.jsonObject(with: body) as! [String: [String: Any]]
            let snapshot = request["dictionary"]!
            precondition(snapshot["hints"] == nil)
            precondition(snapshot["spelling"] as? String == value.spelling)
            precondition(snapshot["builtinsEnabled"] as? Bool == value.builtinsEnabled)
        }

        // Use the same input for dictation and diarized recordings. Neither
        // the built-in nor a personal rule may rewrite another rule's output.
        let sample = Transcript(speakers: [:], cues: [
            .init(start: 10, end: 100, speaker: "a", text: "ФИПО, Фипо, фипотест. Фиппо.")
        ])
        for diarize in [true, false] {
            let result = initial.apply(to: sample, distinguishSpeakers: diarize)
            precondition(result.cues.first?.text == "Fippo, Fippo, фипотест. Фиппо.")
            precondition(disabled.apply(to: sample, distinguishSpeakers: diarize) == sample)
            let override = TranscriptionDictionary(spelling: "Фипо = Моё\nМоё = Продукт")
            precondition(override.apply(to: sample, distinguishSpeakers: diarize).cues.first?.text == "Моё, Моё, фипотест. Фиппо.")
            let chain = TranscriptionDictionary(spelling: "Fippo = Продукт\nФиппо = фипо")
            precondition(chain.apply(to: sample, distinguishSpeakers: diarize).cues.first?.text == "Fippo, Fippo, фипотест. фипо.")
        }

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
        device.select(nil, legacy: .init(spelling: "old = one"))
        var server = DictionaryRevision(.empty, revision: 0)
        var conflict = false
        let exchange: DictionarySync.Transfer = { value in
            guard let value else { return server }
            if conflict {
                conflict = false
                server = .init(.init(spelling: "old = one\nremote = two"), revision: 2)
                throw DictionaryConflict(current: server)
            }
            precondition(value.revision == server.revision)
            server = .init(value.value, revision: server.revision + 1)
            return server
        }
        device.select("a", transfer: exchange)
        let first = await device.sync()
        precondition(first && server.spelling == "old = one\n" + initial.spelling && !server.builtinsEnabled)
        device.spelling += "\nlocal = three"
        conflict = true
        let second = await device.sync()
        precondition(second && server.spelling == "old = one\nremote = two\nфипо = Fippo\nlocal = three" && server.revision == 3)
        device.select(nil)
        device.select("b")
        precondition(device.value == initial)
        let restored = DictionarySync(defaults: defaults)
        restored.select("a", transfer: exchange)
        precondition(restored.value == server.value)
        server = .init(.empty, revision: 4)
        let cleared = await restored.sync()
        precondition(cleared && restored.value == initial && server.value == initial)
        restored.forget("a")

        // A pre-switch draft and its base both survive the upgrade. A
        // remote opt-out must win while the old draft changes only text.
        let legacy = #"{"local":{"hints":"term","spelling":"x = y"},"base":{"revision":4,"hints":"","spelling":""}}"#
        defaults.set(Data(legacy.utf8), forKey: "transcriptionDictionary.account.legacy")
        restored.select("legacy", transfer: exchange)
        precondition(restored.value == .init(spelling: "x = y\nфипо = Fippo", builtinsEnabled: false))
        server = .init(disabled, revision: 5)
        let migrated = await restored.sync()
        precondition(migrated && server.value == .init(spelling: "x = y", builtinsEnabled: false))
        let saved = try JSONEncoder().encode(server)
        let decoded = try JSONDecoder().decode(DictionaryRevision.self, from: saved)
        precondition(decoded == server)
        precondition(!String(decoding: saved, as: UTF8.self).contains("hints"))
        defaults.set(Data(legacy.utf8), forKey: "transcriptionDictionary.account.inactive")
        defaults.set("старое", forKey: "dictationHints")
        _ = DictionarySync(defaults: defaults)
        let cleaned = defaults.data(forKey: "transcriptionDictionary.account.inactive")!
        precondition(defaults.object(forKey: "dictationHints") == nil)
        precondition(!String(decoding: cleaned, as: UTF8.self).contains("hints"))
        precondition(String(decoding: cleaned, as: UTF8.self).contains("x = y"))

        // Edit the ordinary starter line, then remove it offline. An untouched
        // guest, restart, server refresh and fresh install must all respect it.
        server = .init(.empty, revision: 0)
        restored.select(nil)
        precondition(restored.value == initial)
        restored.spelling = "Фипо → Моё"
        restored.select("edited", transfer: exchange)
        let customized = await restored.sync()
        precondition(customized && server.spelling == "Фипо → Моё" && !server.builtinsEnabled)
        precondition(restored.value.apply(to: sample, distinguishSpeakers: false).cues[0].text.hasPrefix("Моё, Моё"))
        restored.spelling = ""
        let restarted = DictionarySync(defaults: defaults)
        restarted.select("edited", transfer: exchange)
        precondition(restarted.value == disabled)
        let removed = await restarted.sync()
        precondition(removed && server.value == disabled)
        let revision = server.revision
        restarted.select("new-device", transfer: exchange)
        let downloaded = await restarted.sync()
        precondition(downloaded && restarted.value == disabled && server.revision == revision)
        precondition(restarted.value.apply(to: sample, distinguishSpeakers: true) == sample)
        // The same deletion before the first login overrides a legacy default.
        restarted.select(nil)
        restarted.spelling = ""
        server = .init(.empty, revision: 0)
        restarted.select("new-account", transfer: exchange)
        let firstLogin = await restarted.sync()
        precondition(firstLogin && server.value == disabled)
        print("Dictionary smoke passed")
    }
}
