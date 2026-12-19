#if DEBUG && targetEnvironment(simulator)
import ActivityKit
import CryptoKit
import AVFoundation
import Foundation

/// Runs the production engine with an explicitly prepared simulator fixture.
/// Runtime and model files are supplied by the test rather than bundled in the app.
enum IntegrationSmoke {
    // На симуляторе используем настоящий AVAudioPlayer с тестовым WAV.
    // Держим жест дольше двух тиков таймера, чтобы заметить откат ползунка.
    @MainActor
    static func runPlayback(library: Library) async {
        let directory = URL.documentsDirectory.appending(path: "IntegrationTest", directoryHint: .isDirectory)
        let result = directory.appending(path: "playback-result.txt")
        let id = UUID()
        do {
            guard await library.importAudio(directory.appending(path: "playback.wav"), id: id),
                  let item = library.item(id) else { throw AppError.message("Не удалось открыть тестовый WAV.") }
            defer { library.closePlayer(); library.erase(item) }
            guard item.duration >= 10 else { throw AppError.message("Для теста нужно 10 секунд аудио.") }
            for (seconds, resume) in [(2.0, false), (6.0, true), (1.0, false)] {
                if library.playbackProbe.playing != resume { library.play(item) }
                library.scrub(item, editing: true)
                let pausedAt = library.playbackProbe.time
                for offset in 1...40 {
                    library.seek(item, to: seconds * Double(offset) / 40)
                    try await Task.sleep(for: .milliseconds(10))
                    let probe = library.playbackProbe
                    guard !probe.playing, abs(probe.time - pausedAt) < 0.02 else {
                        throw AppError.message("Плеер двигался во время перемотки.")
                    }
                }
                guard library.playbackClock == seconds else { throw AppError.message("Счётчик отстал.") }
                library.scrub(item, editing: false)
                let probe = library.playbackProbe
                guard probe.playing == resume, abs(probe.time - seconds) < 0.1 else {
                    throw AppError.message("При отпускании нарушена позиция или состояние плеера.")
                }
                try await Task.sleep(for: .milliseconds(250))
                if resume && library.playbackProbe.time <= seconds {
                    throw AppError.message("Звук не возобновился.")
                }
            }
            for destination in [nil, UUID()] {
                library.play(item, from: 3)
                library.showRecording(item.id)
                guard library.playbackProbe.playing else { throw AppError.message("Остановка в карточке.") }
                library.showRecording(destination)
                guard library.playbackID == nil, !library.playbackProbe.playing, library.playbackClock == 0 else {
                    throw AppError.message("После выхода из карточки остался звук.")
                }
            }
            guard item.recordedAt == item.created.timeIntervalSince1970 else { throw AppError.message("Нет даты.") }
            let parts = Transcript(speakers: ["a":"A"], cues: [
                .init(start: 0, end: 15000, speaker: "a", text: "уже с"),
                .init(start: 15000, end: 21000, speaker: "a", text: "ним.")
            ])
            let captions = TranscriptExport(parts, title: "Test", includeSpeakers: false, includeTimes: true)
            let srt = String(decoding: try captions.data(for: .srt), as: UTF8.self)
            guard srt.contains("уже с ним."), !srt.contains("00:00:15"),
                  parts.withCabinetVersion(1).joinedCues.count == 2 else { throw AppError.message(srt) }
            let movie = directory.appending(path: "test.mp4")
            if FileManager.default.fileExists(atPath: movie.path) {
                let output = try await AudioImport.withUploadAudio(from: movie) { url in
                    let asset = AVURLAsset(url: url)
                    guard url != movie, try await asset.loadTracks(withMediaType: .video).isEmpty,
                          try await asset.loadTracks(withMediaType: .audio).count == 1 else {
                        throw AppError.message("Видео в отправке.")
                    }
                    return url
                }
                guard !FileManager.default.fileExists(atPath: output.path) else { throw AppError.message("Остался M4A.") }
            }
            library.play(item, from: 3)
            library.scrub(item, editing: true)
            library.showRecording(nil)
            library.scrub(item, editing: false)
            guard library.playbackID == nil else { throw AppError.message("Открылся закрытый плеер.") }
            try "PASS".write(to: result, atomically: true, encoding: .utf8)
        } catch {
            try? error.localizedDescription.write(to: result, atomically: true, encoding: .utf8)
        }
    }

    // Два диапазона, последний короче первого. Реальный SHA и файловая
    // система проверяют, что при перезапуске сборка идёт с диска по порядку.
    private static func checkModelParts() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let sample = Data(repeating: 7, count: 16 * 1024 * 1024) + Data([1, 2, 3])
        let hash = SHA256.hash(data: sample).map { String(format: "%02x", $0) }.joined()
        let url = URL(string: "https://example.invalid/weights")!
        let model = ModelTransfer(destination: root.appending(path: "weights"), sha256: hash,
                                  size: Int64(sample.count), primary: url, mirror: url)
        let parts = model.parts(mirrored: false)
        precondition(parts.count == 2 && parts[1].count == 3)
        precondition(parts[1].request.value(forHTTPHeaderField: "Range") == "bytes=16777216-16777218")
        try files.createDirectory(at: model.staging, withIntermediateDirectories: true)
        let temp = root.appending(path: "received")
        try sample.suffix(3).write(to: temp)
        let wrong = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
                                    headerFields: ["Content-Range": "bytes 0-2/\(sample.count)"])
        do {
            try parts[1].accept(temp, response: wrong)
            preconditionFailure("Принят чужой диапазон")
        } catch is AppError {}
        let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 16777216-16777218/\(sample.count)"])
        try parts[1].accept(temp, response: response)
        try Data([0]).write(to: parts[0].path)
        do {
            _ = try model.assemble(mirrored: false)
            preconditionFailure("Принята повреждённая модель")
        } catch is ModelTransfer.ChecksumMismatch {}
        precondition(!model.installed)
        try sample.dropLast(3).write(to: parts[0].path)
        try model.publish(model.assemble(mirrored: false))
        precondition(model.installed && !files.fileExists(atPath: model.staging.path))
        let actual = try Data(contentsOf: model.destination)
        precondition(actual == sample)
        let mirror = model.parts(mirrored: true)
        precondition(mirror.count == 1 && mirror[0].request.value(forHTTPHeaderField: "Range") == nil)
    }

    /// Временное хранилище и обычный построитель запроса. Даже если
    /// тест оборвётся, он не меняет статистику пользователя и сервера.
    @MainActor
    private static func checkUsageStatistics() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let stats = UsageStatistics(defaults: defaults)
        let beforeMidnight = ISO8601DateFormatter().date(from: "2026-12-19T20:59:59Z")!
        let nextDay = beforeMidnight.addingTimeInterval(1)
        precondition(stats.enabled)
        let names = ["active", "transcript_ok", "transcript_error", "dictation_ok", "dictation_error"]
        precondition(UsageStatistics.Event.allCases.map(\.rawValue) == names)
        for event in UsageStatistics.Event.allCases {
            let r = stats.request(for: event, at: beforeMidnight)!
            precondition(r.url?.absoluteString == "https://audio2txt.ru/api/v1/ios/usage")
            precondition(r.httpMethod == "POST" && r.httpBody == Data(event.rawValue.utf8))
            precondition(r.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
            precondition(r.value(forHTTPHeaderField: "Cookie") == nil && r.value(forHTTPHeaderField: "Authorization") == nil)
        }
        precondition(stats.request(for: .active, at: beforeMidnight) == nil)
        stats.enabled = false
        let restarted = UsageStatistics(defaults: defaults)
        for event in UsageStatistics.Event.allCases {
            precondition(restarted.request(for: event, at: nextDay) == nil)
        }
        restarted.enabled = true
        precondition(restarted.request(for: .active, at: beforeMidnight) == nil)
        precondition(restarted.request(for: .active, at: nextDay) != nil)
        precondition(restarted.request(for: .active, at: nextDay) == nil)
    }

    @MainActor
    static func runAccountDeletion(library: Library) async {
        checkUsageStatistics()
        library.checkRejectedSession()
        try! await VoiceInput.checkEditKey()
        try! checkModelParts()
        try! await ModelDownloads.checkRecovery()
        checkPendingCloudJobs()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let queued = try! decoder.decode(CloudJob.self, from: Data(#"{"job_id":"a","state":"queued","message":"В очереди","queue_position":2,"finish_seconds":30,"duration_ms":9000}"#.utf8))
        precondition(queued.progressMessage == "В очереди · место 2 · до готовности около 30 с")
        let running = try! decoder.decode(CloudJob.self, from: Data(#"{"job_id":"b","state":"running","message":"62% · Распознавание речи · около 10 с","progress_percent":62,"finish_seconds":10}"#.utf8))
        precondition(running.progressMessage == running.message)
        checkTranscriptChanges()
        // Проверяем в том числе наличие манифеста в собранном приложении.
        let sizes = try! ModelStore.modelSizes()
        precondition(sizes.values.allSatisfy { $0 > 0 })
        let progress = ModelActivity(receivedBytes: 235_000_000, totalBytes: 500_000_000)
        precondition(progress.title == "Загрузка моделей · 47% · 235 из 500 МБ")
        precondition(ModelActivity(receivedBytes: 623, totalBytes: 623).percent == 99)
        precondition(ModelActivity(receivedBytes: 623, totalBytes: 623, verified: true).percent == 100)
        let local = Transcript(speakers: [:], cues: [.init(start: 0, end: 100, speaker: nil, text: "Локально")])
        let copy = Recording.CabinetCopy(id: "cloud", version: 1, audio: false, text: local)
        // Ручной обмен после перезапуска должен получить последнее действие,
        // в том числе если предыдущий ответ сервера ещё в пути.
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var linked = Recording(id: UUID(), title: "sync", created: date, duration: 1, cabinet: ["a":copy])
        linked.setTrashDate(date, account: "a")
        let encoded = try! JSONEncoder().encode(linked)
        linked = try! JSONDecoder().decode(Recording.self, from: encoded)
        precondition(linked.deletedAt == date && linked.sharedTrashOwner == "a")
        precondition(linked.pendingEdits?["a"]?.trash == .move(date))
        linked.setTrashDate(nil, account: "a")
        linked.acknowledge(.init(trash: .move(date)), owner: "a")
        precondition(linked.deletedAt == nil && linked.pendingEdits?["a"]?.trash == .restore)
        var guest = Recording(id: UUID(), title: "guest", created: date, duration: 1, localText: local)
        guest.setTrashDate(date, account: "a")
        precondition(guest.deletedAt == date && guest.sharedTrashOwner == nil && guest.pendingEdits == nil)
        var rows = [
            Recording(id: UUID(), title: "trash", created: .now, duration: 1, deletedAt: .now, cabinet: ["a":copy]),
            Recording(id: UUID(), title: "local", created: .now, duration: 1, localText: local,
                      automaticSyncAccountID: "a", cabinet: ["a":copy], jobs: ["a":"old"], suppressedCabinet: ["a"]),
            Recording(id: UUID(), title: "both", created: .now, duration: 1, cabinet: ["b":copy, "a":copy]),
            Recording(id: UUID(), title: "audio", created: .now, duration: 1, audioFile: "test.m4a", jobs: ["a":"job"])
        ]
        precondition(rows[0].visible(to: "a") && !rows[0].visible(to: "b"))
        precondition(!rows[1].visible(to: "b") && rows[2].visible(to: "b"))
        precondition(guest.visible(to: "b"))
        Recording.clearCabinet("a", from: &rows)
        Recording.clearCabinet("a", from: &rows)
        let saved = try! JSONDecoder().decode([Recording].self, from: JSONEncoder().encode(rows))
        precondition(saved.count == 3 && saved[0].localText == local && saved[2].audioFile == "test.m4a")
        precondition(!saved[0].includedInSync(for: "b", automatic: false) && saved[1].cabinet["b"] != nil)
        precondition(saved.allSatisfy { $0.cabinet["a"] == nil && $0.jobs["a"] == nil && !$0.suppressedCabinet.contains("a") })
        precondition(AudioRetention.defaultDays == 365)
        let starter = TranscriptionDictionary.empty.forEditing
        precondition(starter.spelling == "фипо = Fippo" && !starter.builtinsEnabled)
        let deleted = TranscriptionDictionary(hints: "", spelling: "", builtinsEnabled: false)
        precondition(deleted.forEditing == deleted)
        precondition(TranscriptionDictionary(hints: "", spelling: "ФИПО → Свой").forEditing.spelling == "ФИПО → Свой")
        try! "PASS".write(to: URL.documentsDirectory.appending(path: "account-smoke.txt"), atomically: true, encoding: .utf8)
    }

    @MainActor
    static func checkTranscriptChanges() {
        let owner = "a"
        var row = Recording(id: UUID(), title: "Диалог", created: .now, duration: 6, audioFile: "dialogue.m4a")
        func cardVersion(_ version: Int, revision: Int, ready: Bool) -> CloudEntry {
            CloudEntry(id: "card", title: row.title, duration: 6000, created: 1,
                       recordedAt: nil, needsRecordedAt: nil, version: version, audio: false,
                       localId: row.id, documentVersion: revision, hasTranscript: ready, recordingSource: "iOS")
        }
        var card = cardVersion(1, revision: 0, ready: false)
        row.beginUpload(owner: owner)
        Library.apply(CloudDocument(entry: card, document: nil), to: &row, owner: owner)
        precondition(!row.hasText && row.textSavedAt == nil && row.recordingSource == "iOS")
        precondition(row.audioFile == "dialogue.m4a" && row.links[owner]?.audio == false)

        let source = Transcript(speakers: ["1": "Анна", "2": "Павел"], cues: [
            .init(start: 0, end: 2000, speaker: "1", text: "Добрый день"),
            .init(start: 2100, end: 4000, speaker: "2", text: "Привет"),
            .init(start: 4300, end: 5800, speaker: "1", text: "Как дела?")
        ])
        row.offerRecognition(source, key: owner)
        precondition(row.sendableEdit(owner)?.baseDocumentVersion == -1)
        card = cardVersion(2, revision: 0, ready: true)
        Library.apply(CloudDocument(entry: card, document: source), to: &row, owner: owner, sent: source)
        precondition(row.links[owner]?.id == card.id && row.sendableEdit(owner) == nil)

        // Меняем первую и вторую реплики офлайн. Сервер успевает изменить
        // вторую и третью. Пользователю следует показать только один спор.
        func replacing(_ text: Transcript, _ i: Int, _ value: String) -> Transcript {
            let old = text.cues[i]
            return text.replacing(i, with: .init(start: old.start, end: old.end, speaker: old.speaker, text: value))
        }
        let local = replacing(replacing(source, 0, "Добрый вечер"), 1, "Здравствуйте")
        let remote = replacing(replacing(source, 1, "Привет!"), 2, "Как вы?")
        let edit = TranscriptSnapshot(row, key: owner, current: source, mode: .edit)
        row.acceptTranscript(edit, result: local)
        row = try! JSONDecoder().decode(Recording.self, from: JSONEncoder().encode(row))
        precondition(row.workingText(owner)?.matches(local) == true)
        precondition(row.history(owner).original?.matches(source) == true)
        precondition(row.workingText(row.editorKey("b"))?.matches(source) == true)
        card = cardVersion(3, revision: 1, ready: true)
        Library.apply(CloudDocument(entry: card, document: remote), to: &row, owner: owner)
        precondition(row.history(owner).disputed == [1] && row.sendableEdit(owner) == nil)
        let conflict = TranscriptSnapshot(row, key: owner, current: row.workingText(owner)!, mode: .conflict)
        let combined = conflict.choosingRemote([1])
        precondition(combined.cues.map(\.text) == ["Добрый вечер", "Привет!", "Как вы?"])
        row.acceptTranscript(conflict, result: combined)
        precondition(row.sendableEdit(owner)?.baseDocumentVersion == 1)
        precondition(row.sendableEdit(owner)?.document?.matches(combined) == true)

        // Повторное распознавание и перезапуск не должны затереть правки.
        row.offerRecognition(source, key: owner)
        row = try! JSONDecoder().decode(Recording.self, from: JSONEncoder().encode(row))
        let preview = TranscriptSnapshot(row, key: owner, current: row.workingText(owner)!, mode: .preview)
        precondition(preview.current.matches(combined) && source.matches(preview.alternative))
        row.acceptTranscript(preview, result: preview.current)
        precondition(row.history(owner).preview == nil && row.sendableEdit(owner) != nil)
        row.detach(owner)
        precondition(row.links[owner] == nil && row.workingText(owner)?.matches(combined) == true)
        precondition(row.sendableEdit(owner) == nil && row.firstUpload(owner).edited)

        // Ручная граница между репликами одного говорящего сохраняется
        // при повторном чтении. Возврат к предыдущей версии обратим.
        let split = try! source.split(0, at: 6)
        let timed = try! split.retimed(0, from: "00:00.100", to: "00:01.000", duration: 6000)
        let offline = TranscriptSnapshot(row, key: "", current: source, mode: .edit)
        row.acceptTranscript(offline, result: timed)
        row = try! JSONDecoder().decode(Recording.self, from: JSONEncoder().encode(row))
        precondition(row.deviceText?.editable.cues.count == 4 && row.deviceText?.cues.first?.start == 100)
        precondition(row.history("").previous?.matches(source) == true)
        precondition(split.joiningNext(0).matches(source))
        precondition(timed.mergingSpeakers(["2"], into: "1").speakers.count == 1)
    }

    @MainActor
    static func checkPendingCloudJobs() {
        // Пока две записи обрабатываются, синхронизация приносит
        // предыдущую расшифровку первой. После чтения индекса должны
        // остаться обе ссылки на новые задания и ссылка второго аккаунта.
        var rows = [
            Recording(id: UUID(), title: "Первая", created: .now, duration: 1, audioFile: "one.m4a",
                      jobs: ["a": "pending-1", "b": "other"]),
            Recording(id: UUID(), title: "Вторая", created: .now, duration: 1, audioFile: "two.m4a",
                      jobs: ["a": "pending-2"])
        ]
        rows[0].requestStart("pending-1", owner: "a", dictionary: .empty)
        let expected = rows.map(\.jobs)
        let old = CloudEntry(id: "old", title: "Первая", duration: 1000, created: 1,
                             recordedAt: nil, needsRecordedAt: nil, version: 3, audio: false,
                             localId: rows[0].id, documentVersion: 1)
        let text = Transcript(speakers: [:], cues: [.init(start: 0, end: 100, speaker: nil, text: "Ранее")])
        Library.apply(CloudDocument(entry: old, document: text), to: &rows[0], owner: "a")
        var restored = try! JSONDecoder().decode([Recording].self, from: JSONEncoder().encode(rows))
        precondition(restored[0].cabinet["a"]?.id == old.id && restored.map(\.jobs) == expected)
        precondition(restored[1].takeStart("pending-2", owner: "a") == nil)
        precondition(restored[0].takeStart("other", owner: "b") == nil)
        precondition(restored[0].takeStart("obsolete", owner: "a") == nil)
        precondition(restored[0].takeStart("pending-1", owner: "a") == .empty)
        precondition(restored[0].takeStart("pending-1", owner: "a") == nil)
    }

    @MainActor
    static func runRecordingActivity(library: Library) async {
        let directory = URL.documentsDirectory.appending(path: "IntegrationTest", directoryHint: .isDirectory)
        let result = directory.appending(path: "recording-activity.txt")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            await library.startCapture()
            guard let capture = library.capture else {
                throw AppError.message(library.error ?? "Не удалось включить тестовую запись.")
            }
            defer {
                if library.capture?.id == capture.id { library.stopCapture() }
                if let item = library.item(capture.id) { library.erase(item) }
            }
            guard Activity<RecordingActivity>.activities.contains(where: { $0.attributes.recordingID == capture.id }) else {
                throw AppError.message("Система не создала Live Activity.")
            }
            try await Task.sleep(for: .milliseconds(500))
            _ = try await SetRecordingPaused(id: capture.id, pause: true).perform()
            let elapsed = library.capture?.elapsed
            _ = try await SetRecordingPaused(id: capture.id, pause: true).perform()
            try await Task.sleep(for: .milliseconds(400))
            guard library.capture?.paused == true, library.capture?.elapsed == elapsed else {
                throw AppError.message("Повторная пауза возобновила запись или таймер продолжил ход.")
            }
            _ = try await SetRecordingPaused(id: capture.id, pause: false).perform()
            try await Task.sleep(for: .milliseconds(500))
            guard library.capture?.paused == false else { throw AppError.message("Запись не возобновилась.") }
            _ = try await StopRecordingActivity(id: capture.id).perform()
            try await Task.sleep(for: .milliseconds(800))
            guard library.capture == nil, library.item(capture.id)?.audioFile != nil,
                  !Activity<RecordingActivity>.activities.contains(where: { $0.attributes.recordingID == capture.id }) else {
                throw AppError.message("После остановки запись не сохранилась или карточка осталась открыта.")
            }
            try "ok".write(to: result, atomically: true, encoding: .utf8)
        } catch {
            try? error.localizedDescription.write(to: result, atomically: true, encoding: .utf8)
        }
    }

    // Отдельный симулятор, реальные копии WAV, без облака. Дожидаемся
    // событий очереди, а не пытаемся угадать скорость конкретного устройства.
    @MainActor
    static func runQueue(library: Library) async {
        let root = URL.documentsDirectory
        let output = root.appending(path: "queue-smoke.txt")
        var fixtures = [Recording]()
        defer { for item in fixtures { library.erase(item) } }
        do {
            func require(_ ok: Bool, _ why: String) throws {
                if !ok { throw AppError.message(why) }
            }
            func wait(_ condition: () -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(90)
                while !condition() {
                    try require(ContinuousClock.now < deadline, "Не дождались этапа очереди.")
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            let source = root.appending(path: "voice-test.wav")
            for n in 1...4 {
                let id = UUID()
                guard await library.importAudio(source, title: "Тест очереди \(n)", id: id),
                      let entry = library.item(id) else { throw AppError.message("Ошибка импорта WAV.") }
                fixtures.append(entry)
            }
            let a = fixtures[0], b = fixtures[1], c = fixtures[2], d = fixtures[3]
            // Ошибка чтения копии C должна пропустить вперёд D. Исходный
            // тестовый WAV и файлы настоящей библиотеки не затрагиваем.
            try FileManager.default.removeItem(at: library.audioURL(c)!)
            var tasks = [Task<Void, Never>]()
            for item in fixtures {
                tasks.append(Task { await library.transcribe(item, speakers: false) })
                try await wait { library.running[item.id] != nil }
            }
            try require(library.recognizingIDs == [a.id] && library.running[d.id] == "В очереди · №4",
                        "Одновременный запуск или неверная нумерация.")
            await library.transcribe(b, speakers: true)
            library.cancelLocalTranscription(b.id)
            try require(library.running[b.id] == nil && library.running[c.id] == "В очереди · №2" &&
                        library.running[d.id] == "В очереди · №3", "Ошибка снятия из середины.")
            try await wait { library.running[a.id]?.contains("Распознавание речи") == true }
            library.cancelLocalTranscription(a.id)
            try require(library.localAction(a.id) == nil && library.recognizingIDs == [a.id],
                        "Отменённое задание не дождалось движка.")
            for task in tasks { await task.value }
            try require(library.running.isEmpty && library.recognizingIDs.isEmpty && library.error != nil,
                        "После ошибки остались занятые записи.")
            try require([a,b,c].allSatisfy { library.item($0.id)?.localText == nil } &&
                        library.item(d.id)?.localText != nil, "Результат попал в другую запись.")
            library.error = nil
            await library.transcribe(a, speakers: false)
            try require(library.item(a.id)?.localText == library.item(d.id)?.localText &&
                        library.item(a.id)?.localText != nil, "Не удалось повторить распознавание.")
            try "PASS".write(to: output, atomically: true, encoding: .utf8)
        } catch {
            try? error.localizedDescription.write(to: output, atomically: true, encoding: .utf8)
        }
    }

    @MainActor
    static func run(library: Library) async {
        let directory = URL.documentsDirectory.appending(path: "IntegrationTest", directoryHint: .isDirectory)
        let modelStore = ModelStore()
        let input = directory.appending(path: "sample.m4a")
        let log = directory.appending(path: "result.json")
        guard FileManager.default.fileExists(atPath: input.path) else { return }
        do {
            let first = try await LocalEngine.transcribe(input, models: modelStore, speakers: false) { _, _ in }
            let second = try await LocalEngine.transcribe(input, models: modelStore, speakers: true) { _, _ in }
            guard !first.cues.isEmpty, !second.cues.isEmpty,
                  first.cues.allSatisfy({ $0.start >= 0 && $0.end > $0.start && $0.speaker == nil }),
                  second.cues.allSatisfy({ $0.start >= 0 && $0.end > $0.start }) else {
                throw AppError.message("Один из движков вернул пустой текст или некорректный таймкод.")
            }
            let fixtureID = UUID()
            guard await library.importAudio(input, title: "Тестовая запись", id: fixtureID),
                  let imported = library.item(fixtureID) else {
                throw AppError.message("Библиотека не импортировала аудио.")
            }
            defer { library.erase(imported) }
            guard await library.importAudio(input, id: fixtureID),
                  library.items.filter({ $0.id == fixtureID }).count == 1 else {
                throw AppError.message("Повторный импорт создал дубликат.")
            }
            library.removeFromPhone(imported)
            guard library.trash.contains(where: { $0.id == fixtureID }) else {
                throw AppError.message("Аудио не оказалось в корзине.")
            }
            library.restore(imported)
            await library.transcribe(imported, speakers: true)
            guard let saved = Library().item(fixtureID), saved.deletedAt == nil, saved.localText == second else {
                throw AppError.message("Текст или исходник не сохранились в библиотеке после перезапуска.")
            }
            guard let audio = library.audioURL(saved), let savedAt = saved.textSavedAt,
                  let cutoff = Calendar.current.date(byAdding: .day, value: AudioRetention.defaultDays, to: savedAt) else {
                throw AppError.message("У записи отсутствуют данные для проверки срока хранения.")
            }
            library.applyAudioRetention(days: AudioRetention.defaultDays, now: cutoff.addingTimeInterval(-1))
            guard FileManager.default.fileExists(atPath: audio.path) else {
                throw AppError.message("Аудио удалено до истечения срока хранения.")
            }
            library.applyAudioRetention(days: AudioRetention.defaultDays, now: cutoff)
            guard !FileManager.default.fileExists(atPath: audio.path),
                  library.item(fixtureID)?.audioFile == nil, library.item(fixtureID)?.localText == second else {
                throw AppError.message("После окончания срока приложение должно удалить аудио и сохранить текст.")
            }
            let export = TranscriptExport(second, title: "Тест", includeSpeakers: true, includeTimes: true)
            for format in ExportFormat.allCases {
                try export.data(for: format).write(to: directory.appending(path: "export." + format.rawValue))
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "offline": try JSONSerialization.jsonObject(with: JSONEncoder().encode(first)),
                "speakers": try JSONSerialization.jsonObject(with: JSONEncoder().encode(second))
            ], options: [.prettyPrinted, .sortedKeys])
            try data.write(to: log, options: .atomic)
        } catch {
            if let data = try? JSONSerialization.data(withJSONObject: ["error": error.localizedDescription]) {
                try? data.write(to: log, options: .atomic)
            }
        }
    }
}
#endif


#if DEBUG
import CryptoKit
import Foundation
import UIKit

/// Проверяет штатный мост WebKit и модели на телефоне и в симуляторе.
/// Не вызывает импорт, запись, облако и обслуживание библиотеки.
enum DictationSmoke {
    private struct Sample: Encodable {
        let sha256: String
        let dictation: Transcript
        let regular: Transcript?
        let diarized: Transcript?
    }

    private struct Report: Encodable {
        var samples = [String: Sample]()
        var errors = [String: String]()
    }

    @MainActor
    static func run() async {
        let files = FileManager.default
        let folder = URL.temporaryDirectory.appending(path: "Audio2TXTVAD", directoryHint: .isDirectory)
        let destination = folder.appending(path: "result.json")
        guard files.fileExists(atPath: folder.path) else { return }
        let idle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = idle }

        var report = Report()
        do {
            // Скрипт готовит WAV на Mac. На устройстве удаляем только эти
            // имена из списка и только при совпадении байтов с манифестом теста.
            let manifest = try JSONDecoder().decode([String: String].self,
                from: Data(contentsOf: folder.appending(path: "fixtures.json")))
            let models = ModelStore()
            for name in ["silence", "noise", "okay-en", "okay-ru", "phrase", "noise-last", "noise-first", "dictionary"] {
                let source = folder.appending(path: "vad-\(name).wav")
                do {
                    let digest = SHA256.hash(data: try Data(contentsOf: source))
                        .map { String(format: "%02x", $0) }.joined()
                    guard manifest[name] == digest else {
                        throw AppError.message("Контрольная сумма тестового WAV не совпала.")
                    }
                    defer {
                        do { try files.removeItem(at: source) }
                        catch { report.errors["cleanup-\(name)"] = error.localizedDescription }
                    }
                    let dictionary = name == "dictionary"
                        ? TranscriptionDictionary(hints: "Трелио", spelling: "трелио = Трелио")
                        : .empty
                    let dictation = try await LocalEngine.transcribe(source, models: models, speakers: false,
                        dictation: true, dictionary: dictionary) { _, _ in }
                    // При наличии речи Silero должен пропустить исходный PCM
                    // без изменения слов и времени. Сравниваем с тем же файлом
                    // в обычном режиме без разделения по говорящим.
                    var regular: Transcript?
                    if ["okay-en", "okay-ru", "phrase", "dictionary"].contains(name) {
                        regular = try await LocalEngine.transcribe(source, models: models, speakers: false,
                                                                    dictionary: dictionary) { _, _ in }
                    }
                    // A second pass on the same WAV exercises the normal
                    // speaker pipeline with the same dictionary as dictation.
                    var diarized: Transcript?
                    if name == "dictionary" {
                        diarized = try await LocalEngine.transcribe(source, models: models, speakers: true,
                                                                    dictionary: dictionary) { _, _ in }
                    }
                    report.samples[name] = Sample(sha256: digest, dictation: dictation, regular: regular,
                                                  diarized: diarized)
                } catch {
                    // Продолжаем остальные независимые случаи и их очистку.
                    report.errors[name] = error.localizedDescription
                }
            }
        } catch { report.errors["fixtures"] = error.localizedDescription }

        // Внешний процесс забирает один завершённый отчёт после очистки.
        // Промежуточный JSON не принимается за успешный прогон.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        do { try encoder.encode(report).write(to: destination, options: .atomic) }
        catch { print("Audio2TXT VAD smoke: \(error.localizedDescription)") }
    }
}

/// A hardware and simulator check of the actual offline engine. It uses
/// only the prepared fixture folder and never inserts test content in the library.
enum OverlapSmoke {
    @MainActor
    static func run() async {
        let directory = URL.documentsDirectory.appending(path: "OverlapFixture", directoryHint: .isDirectory)
        let source = directory.appending(path: "speaker-dialogue.wav")
        let destination = directory.appending(path: "ios-speaker-dialogue.json")
        let timing = directory.appending(path: "ios-overlap-seconds.txt")
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        // Удаляем только переданный тестовым скриптом WAV из специальной
        // папки, без очистки каталога приложения через devicectl.
        defer {
            if ProcessInfo.processInfo.arguments.contains("--audio2txt-clean-fixture") {
                try? FileManager.default.removeItem(at: source)
            }
        }
        // Physical devices may auto-lock during inference. Keep only the
        // explicitly launched diagnostic awake, and restore the prior state.
        let previousIdlePolicy = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = previousIdlePolicy }
        // Измеряем и ожидание запуска, как при нажатии кнопки в библиотеке.
        // В чистом foreground-тесте при сворачивании приложения iOS может
        // приостановить обработку до возврата на экран. Тест должен получать
        // ту же возможность продолжить работу, что и обычная расшифровка.
        let started = ProcessInfo.processInfo.systemUptime
        try? FileManager.default.removeItem(at: destination)
        try? FileManager.default.removeItem(at: timing)
        if #available(iOS 26, *) {
            await BackgroundTranscription.shared.run { task in
                await measure(source, destination, timing, started) { label, percent in
                    task?.updateTitle("Проверка Audio2TXT", subtitle: label)
                    task?.progress.completedUnitCount = Int64(percent)
                }
            }
        } else {
            _ = await measure(source, destination, timing, started) { _, _ in }
        }
    }

    @MainActor
    private static func measure(_ source: URL, _ destination: URL, _ timing: URL, _ started: TimeInterval,
                                report: @escaping @MainActor (String, Int) -> Void) async -> Bool {
        do {
            let state = source.deletingLastPathComponent().appending(path: "progress.txt")
            // Только диагностические показатели контрольного WAV. Изменения
            // состояния записываем в память и сбрасываем одним файлом после
            // замера, чтобы не добавлять запись на диск в цикл обработки.
            var phases = [[String: Any]]()
            defer {
                if let data = try? JSONSerialization.data(withJSONObject: phases) {
                    try? data.write(to: source.deletingLastPathComponent().appending(path: "phases.json"), options: .atomic)
                }
            }
            var displayedPercent = 0
            var displayedStatus = ""
            // Один WAV прогоняем через оба режима обычной расшифровки. Сравнение
            // с сервером использует полный JSON до группировки строк для чтения.
            let speakers = !ProcessInfo.processInfo.arguments.contains("--audio2txt-no-speakers")
            let result = try await LocalEngine.transcribe(source, models: ModelStore(), speakers: speakers) { label, percent in
                // Передача пакетов загрузчика повторяет один процент много раз.
                // Как и в библиотеке, обновляем интерфейс лишь при изменении.
                let percent = max(percent, displayedPercent)
                guard label != displayedStatus || percent != displayedPercent else { return }
                displayedStatus = label
                displayedPercent = percent
                phases.append(["seconds": ProcessInfo.processInfo.systemUptime - started,
                               "thermal": ProcessInfo.processInfo.thermalState.rawValue,
                               "app": UIApplication.shared.applicationState.rawValue,
                               "status": label, "percent": percent])
                report(label, percent)
                try? "\(percent)% \(label)".write(to: state, atomically: true, encoding: .utf8)
            }
            try Task.checkCancellation()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            try String(elapsed).write(to: timing, atomically: true, encoding: .utf8)
            try encoder.encode(result).write(to: destination, options: .atomic)
            return true
        } catch {
            if let data = try? JSONSerialization.data(withJSONObject: ["error": error.localizedDescription]) {
                try? data.write(to: destination, options: .atomic)
            }
            return false
        }
    }
}
#endif
