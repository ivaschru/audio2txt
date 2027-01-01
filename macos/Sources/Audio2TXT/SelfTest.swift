import AppKit
import AVFoundation
import Carbon.HIToolbox
import PDFKit
import Sparkle
import SwiftUI

@MainActor
enum SelfTest {
    private static func checkUpdateSources() throws {
        guard UpdateMode(checks: false, installs: false) == .manual,
              UpdateMode(checks: false, installs: true) == .manual,
              UpdateMode(checks: true, installs: false) == .notify,
              UpdateMode(checks: true, installs: true) == .automatic else {
            throw AppError.message("Неверное сочетание настроек обновлений.")
        }
        let noNetwork = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.downloadError.rawValue),
                                userInfo: [NSUnderlyingErrorKey: URLError(.cannotConnectToHost)])
        let badCertificate = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.downloadError.rawValue),
                                     userInfo: [NSUnderlyingErrorKey: URLError(.serverCertificateUntrusted)])
        let badSignature = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.signatureError.rawValue))
        guard UpdateSources.feed(mirrored: false).hasPrefix("https://github.com/ravelin-ai/audio2txt/releases/download/macos-updates/"),
              UpdateSources.feed(mirrored: true).hasPrefix("https://audio2txt.ru/"),
              UpdateSources.mirrorCanHelp(with: noNetwork),
              !UpdateSources.mirrorCanHelp(with: badCertificate),
              !UpdateSources.mirrorCanHelp(with: badSignature),
              !UpdateSources.mirrorCanHelp(with: nil) else {
            throw AppError.message("Неверный выбор основного или резервного канала обновлений.")
        }
    }

    private static func checkLibraryDisplay() throws {
        let builtIn = NSRect(x: 0, y: 87, width: 1710, height: 986)
        let onVirtualDisplay = NSRect(x: 1710, y: 228, width: 820, height: 849)
        let onBuiltIn = libraryWindowFrame(onVirtualDisplay, in: builtIn, center: true)
        let clipped = NSRect(x: -20, y: 57, width: 820, height: 849)
        guard onBuiltIn == NSRect(x: 445, y: 155.5, width: 820, height: 849),
              libraryWindowFrame(onBuiltIn, in: builtIn, center: false) == onBuiltIn,
              libraryWindowFrame(clipped, in: builtIn, center: false).origin == builtIn.origin else {
            throw AppError.message("Окно библиотеки осталось за пределами выбранного экрана.")
        }

        let suite = "Audio2TXT.WindowRestoreTest." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settingsWindow = UpdateWindowState(showsSettings: true, wasActive: false)
        UpdateWindowState.save(settingsWindow, beforeExiting: "38", to: defaults)
        guard UpdateWindowState.take(afterInstalling: "39", from: defaults) == settingsWindow,
              UpdateWindowState.take(afterInstalling: "39", from: defaults) == nil else {
            throw AppError.message("Окно после обновления должно открываться один раз.")
        }
        UpdateWindowState.save(settingsWindow, beforeExiting: "39", to: defaults)
        guard UpdateWindowState.take(afterInstalling: "39", from: defaults) == nil else {
            throw AppError.message("Обычный перезапуск не должен открывать библиотеку.")
        }
        UpdateWindowState.save(settingsWindow, beforeExiting: "39", to: defaults)
        UpdateWindowState.save(nil, beforeExiting: "39", to: defaults)
        guard UpdateWindowState.take(afterInstalling: "40", from: defaults) == nil else {
            throw AppError.message("Закрытое окно не должно появляться после обновления.")
        }
    }

    static func run() throws {
        try checkUpdateSources()
        try checkLibraryDisplay()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audio2txt-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = AudioMixer.format
        // Distinct frequencies show whether both inputs are actually present
        // and whether the system track enters at its own presentation time.
        for (name, frequency) in [("mic.caf", 440.0), ("system.caf", 880.0)] {
            let output = try AVAudioFile(forWriting: directory.appendingPathComponent(name), settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
            buffer.frameLength = 48_000
            for i in 0..<48_000 {
                buffer.floatChannelData![0][i] = Float(0.15 * sin(2 * .pi * frequency * Double(i) / format.sampleRate))
            }
            try output.write(from: buffer)
        }
        var saveSteps: [Int] = []
        let mixed = try AudioMixer.mix(tracks: [.init(filename: "mic.caf", time: 200.0),
                                                .init(filename: "system.caf", time: 200.5)], directory: directory) {
            saveSteps.append($0)
        }
        guard abs(mixed - 1.5) < 0.001, saveSteps.last == 99,
              saveSteps == Array(Set(saveSteps)).sorted() else {
            throw AppError.message("Неверная длительность или ход сохранения двух дорожек.")
        }
        let output = try AVAudioFile(forReading: directory.appendingPathComponent("mix.m4a"))
        let buffer = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 72_000)!
        try output.read(into: buffer)
        func amplitude(_ range: Range<Int>, frequency: Double) -> Double {
            // Correlate with a sine at the source frequency. Named Float/Double
            // conversions keep this readable and compilable on older Swift SDKs.
            let channel = buffer.floatChannelData![0]
            let radiansPerFrame = (2 * Double.pi * frequency) / format.sampleRate
            var total = 0.0
            for frame in range {
                let phase = Double(frame) * radiansPerFrame
                total += Double(channel[frame]) * sin(phase)
            }
            return abs(total) * 2 / Double(range.count)
        }
        guard amplitude(7000..<16000, frequency: 880) < 0.015,
              amplitude(30000..<42000, frequency: 880) > 0.1,
              amplitude(30000..<42000, frequency: 440) > 0.1,
              amplitude(51000..<64000, frequency: 440) < 0.015 else {
            throw AppError.message("Сведение нарушило взаимный сдвиг дорожек.")
        }

        let cues = (0..<120).map {
            Transcript.Cue(start: $0 * 2000, end: $0 * 2000 + 1000, speaker: "s\($0 % 3)", text: "Реплика \($0 + 1)")
        }
        let input = Transcript(speakers: ["s0": "Первый", "s1": "Второй", "s2": "Третий"], cues: cues)
        let json = try JSONEncoder().encode(input)
        let decoded = try JSONDecoder().decode(Transcript.self, from: json)
        guard decoded == input else { throw AppError.message("Длинная расшифровка не прошла проверку сохранения.") }
        try checkPlaybackSlider(in: directory)
        try checkReadingParagraphs()
        try checkExport(input)
        try checkCopyTranscriptFile(input, in: directory)
        try checkRemoval(input, in: directory)
        try checkRecordingDates(input, in: directory)
        try checkRetention(input, in: directory)
        try checkTrashRetention(input, in: directory)
        try checkMeterCadence()
        try checkMeetingSuggestions()
        try checkRecordingAccess()
        try checkOnboarding()
        try checkDictation()
        try checkDictationFocusRecovery()
        try checkDelayedDictationEditor()
        try checkDictationPasteCompletion()
        try checkFloatingPanels()
    }

    private static func checkRecordingAccess() throws {
        // Reading the current status is separate from asking macOS for access.
        for microphone in [AVAuthorizationStatus.authorized, .notDetermined, .denied, .restricted] {
            for systemAudio in [false, true] {
                let access = RecordingAccess(microphone: microphone, systemAudio: systemAudio)
                guard access.ready == (microphone == .authorized && systemAudio) else {
                    throw AppError.message("Неверное состояние разрешений для записи.")
                }
            }
        }

        // Model the sequence without querying the runner's privacy settings.
        // An earlier denial must not prevent a successful Core Audio
        // probe or grant microphone access.
        var access = RecordingAccess(microphone: .authorized, systemAudio: false)
        access.applySystemProbe(.success(()))
        guard access.ready else { throw AppError.message("Устаревшая проверка заблокировала звук Mac.") }
        access.applySystemProbe(.failure(RecordingAccessError.missing))
        guard !access.ready, access.issue == .missing, access.probeFailure == nil else {
            throw AppError.message("Не распознано отсутствие доступа к звуку Mac.")
        }
        let failure = "Недоступен аудиовход"
        access.applySystemProbe(.failure(AppError.message(failure)))
        guard !access.ready, access.issue == nil, access.probeFailure == failure else {
            throw AppError.message("Ошибка аудиоустройства ошибочно принята за отказ в доступе.")
        }
        access.microphone = .denied
        access.applySystemProbe(.success(()))
        guard access.systemAudio, !access.ready, access.issue == nil, access.probeFailure == nil else {
            throw AppError.message("Повторная проверка не обновила состояние звука Mac независимо от микрофона.")
        }
    }

    private static func checkOnboarding() throws {
        // Use an isolated domain to check persistence across instances without
        // showing the tour or changing the installed app's preferences.
        let suite = "ru.audio2txt.macos.self-test." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw AppError.message("Не удалось создать тестовые настройки онбординга.")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let intro = Onboarding(defaults: defaults)
        intro.offerOnFirstVisit()
        guard intro.step == .intro, intro.showsQuickStart else {
            throw AppError.message("Первый визит не предложил «Быстрый старт».")
        }
        for expected in [Onboarding.Step.add, .transcribe, .export, .dictation] {
            intro.next()
            guard intro.step == expected else {
                throw AppError.message("Шаги «Быстрого старта» показаны не по порядку.")
            }
        }
        intro.back()
        guard intro.step == .export else {
            throw AppError.message("Не удалось вернуться к предыдущему шагу «Быстрого старта».")
        }
        intro.next()
        intro.next()
        intro.offerOnFirstVisit()
        guard intro.step == nil else {
            throw AppError.message("Завершённый «Быстрый старт» снова предложен автоматически.")
        }

        intro.open()
        intro.hideQuickStart()
        let reopened = Onboarding(defaults: defaults)
        reopened.offerOnFirstVisit()
        guard !intro.showsQuickStart, intro.step == nil,
              !reopened.showsQuickStart, reopened.step == nil else {
            throw AppError.message("Скрытие «Быстрого старта» не сохранилось для библиотеки.")
        }
        var closedCount = 0
        reopened.open { closedCount += 1 }
        guard reopened.step == .intro, !reopened.showsQuickStart else {
            throw AppError.message("Настройки не открыли «Быстрый старт» отдельно от кнопки в библиотеке.")
        }
        reopened.dismiss()
        reopened.dismiss()
        guard reopened.step == nil, closedCount == 1 else {
            throw AppError.message("«Быстрый старт» не вернулся к экрану, откуда его открыли.")
        }
    }

    private static func checkDelayedDictationEditor() throws {
        // Model a short utterance ending before Electron exposes the text
        // area. A repeated activation would push its debounce past timeout.
        let start = ContinuousClock.now
        var now = start
        var pid: pid_t = 1
        var prepared: [pid_t] = []
        var jobs: [(Duration, @MainActor () -> Void)] = []
        var posted: [String] = []
        var results: [Bool] = []
        let paste = DictationPaste(attempt: { text in
            guard pid == 2, start.duration(to: now) >= .milliseconds(2100) else { return .waitingForFocus }
            posted.append(text)
            return .posted {}
        }, now: { now }, schedule: { delay, job in
            jobs.append((delay, job))
            return {}
        }, frontmost: { pid }, prepare: { target in
            prepared.append(target)
            return target == 2
        })
        func drain() {
            for _ in 0..<24 where !jobs.isEmpty {
                let (delay, job) = jobs.removeFirst()
                now = now.advanced(by: delay)
                job()
            }
        }
        paste.prepareActiveEditor()
        pid = 2
        paste.finish()
        paste.insert("Первая") { results.append($0) }
        paste.insert(" фраза") { results.append($0) }
        drain()
        guard prepared == [1, 2], posted == ["Первая фраза"], results == [true, true], jobs.isEmpty else {
            throw AppError.message("Вставка не дождалась активного редактора или повторила текст.")
        }
        paste.cancel()
        paste.prepareActiveEditor()
        pid = 1
        let finished = now
        paste.finish()
        paste.insert("Без редактора") { results.append($0) }
        drain()
        guard prepared == [1, 2, 2, 1], posted.count == 1, results.last == false,
              finished.duration(to: now) == .seconds(1), jobs.isEmpty else {
            throw AppError.message("Смена приложения должна вернуть обычное ожидание активного поля.")
        }
    }

    private static func checkDictationPasteCompletion() throws {
        // Моделируем два этапа Chromium. Клиент уже прочитал данные, но
        // редактор ещё проверяет версию буфера перед применением вставки.
        // Поддельные часы позволяют обойтись без пауз, ⌘V и общего буфера.
        var now = ContinuousClock.now
        var job: (@MainActor () -> Void)?
        var progress = DictationPaste.Progress.unchanged
        var posts = 0
        var restores = 0
        var results: [Bool] = []
        let paste = DictationPaste(attempt: { _ in
            posts += 1
            return .posted(restore: { restores += 1 }, progress: { progress })
        }, now: { now }, schedule: { delay, action in
            job = {
                job = nil
                now = now.advanced(by: delay)
                action()
            }
            return { job = nil }
        })
        func start() {
            paste.finish()
            paste.insert("Фраза") { results.append($0) }
        }
        start()
        job?()
        guard posts == 1, restores == 0, results.isEmpty else {
            throw AppError.message("Буфер восстановился до завершения вставки.")
        }
        progress = .ready
        job?()
        guard posts == 1, restores == 1, results == [true], job == nil else {
            throw AppError.message("Отложенная вставка повторилась или не освободила буфер.")
        }

        // Не отправляем ⌘V повторно даже при зависшем редакторе. Если
        // положение курсора неизвестно, сохраняем поведение обычной вставки.
        for state in [DictationPaste.Progress.unchanged, .unknown] {
            progress = state
            let started = now
            start()
            for _ in 0..<12 where job != nil { job?() }
            guard started.duration(to: now) == .seconds(2), job == nil,
                  results.last == (state == .unknown), posts == restores else {
                throw AppError.message("Диктовка не завершила ожидание ответа редактора.")
            }
        }
        start()
        job?()
        paste.cancel()
        guard job == nil, posts == 4, restores == 4, results == [true, false, true] else {
            throw AppError.message("Отмена не сняла ожидание вставки или повторно восстановила буфер.")
        }
    }

    private static func checkDictationFocusRecovery() throws {
        var focusedField: String? = "Заметки/Текст"
        var postingWorks = true
        var posted: [String] = []
        var results: [Bool] = []
        var remainingText = ""
        var restorations = 0
        var instant = ContinuousClock.now
        var jobs: [(delay: Duration, action: @MainActor () -> Void)] = []
        let paste = DictationPaste(attempt: { text in
            guard let focusedField else { return .waitingForFocus }
            guard postingWorks else { return .failed }
            posted.append("\(focusedField):\(text)")
            return .posted { restorations += 1 }
        }, now: { instant }, schedule: { delay, action in
            jobs.append((delay, action))
            return {}
        })
        func tick() {
            let job = jobs.removeFirst()
            instant = instant.advanced(by: job.delay)
            job.action()
        }
        func insert(_ text: String) {
            paste.insert(text) { inserted in
                results.append(inserted)
                if !inserted { remainingText += text }
            }
        }

        // Move to an app with no editor active, then focus its message field.
        // This test never touches Accessibility or the pasteboard.
        insert("первая")
        focusedField = nil
        insert(" вторая")
        guard jobs.count == 1 else { throw AppError.message("Неверная очередь вставки диктовки.") }
        tick()
        insert(" третья")
        guard posted == ["Заметки/Текст:первая"], results == [true], jobs.count == 1 else {
            throw AppError.message("Диктовка попыталась вставить текст в отсутствие активного поля.")
        }
        focusedField = "Мессенджер/Сообщение"
        tick()
        guard jobs.count == 1 else { throw AppError.message("После смены фокуса вставка не возобновилась.") }
        tick()
        guard posted == ["Заметки/Текст:первая", "Мессенджер/Сообщение: вторая третья"],
              results == [true, true, true], restorations == 2,
              jobs.isEmpty else {
            throw AppError.message("При смене приложения диктовка потеряла, повторила или перепутала текст.")
        }

        // A posting error keeps all words queued without a completion.
        // The next fragment can retry in a different field of the same app.
        postingWorks = false
        insert(" четвёртая")
        guard results == [true, true, true], jobs.isEmpty else {
            throw AppError.message("Неудачная вставка потеряла часть диктовки до следующей фразы.")
        }
        focusedField = "Мессенджер/Поиск"
        postingWorks = true
        insert(" пятая")
        guard jobs.count == 1 else { throw AppError.message("Накопленная диктовка не вставилась в активное поле.") }
        tick()
        guard posted == ["Заметки/Текст:первая", "Мессенджер/Сообщение: вторая третья",
                         "Мессенджер/Поиск: четвёртая пятая"],
              results == [true, true, true, true, true], restorations == 3, jobs.isEmpty else {
            throw AppError.message("Диктовка не повторила неудачную вставку вместе со следующей фразой.")
        }

        // With no editor focused at the end, save only the remaining words.
        focusedField = nil
        insert(" шестая")
        insert(" седьмая.")
        paste.finish()
        let finished = instant
        for _ in 0..<8 where !jobs.isEmpty { tick() }
        let remainder = Dictation.Undelivered(text: remainingText, isPartial: results.contains(true))
        guard jobs.isEmpty, posted.count == 3, results == [true, true, true, true, true, false, false],
              finished.duration(to: instant) == .seconds(1), remainder?.text == "шестая седьмая.",
              remainder?.isPartial == true else {
            throw AppError.message("При частичной вставке диктовка не сохранила точный остаток текста.")
        }

        paste.cancel()
        results = []
        remainingText = ""
        focusedField = "Заметки/Текст"
        postingWorks = false
        insert("Вся фраза.")
        paste.finish()
        let whole = Dictation.Undelivered(text: remainingText, isPartial: results.contains(true))
        guard results == [false], jobs.isEmpty, whole?.text == "Вся фраза.", whole?.isPartial == false else {
            throw AppError.message("При полной ошибке вставки диктовка не сохранила всю фразу.")
        }
    }

    private static func checkDictation() throws {
        let defaults = DictationSettings()
        // Обновление не должно сбросить прежние параметры или принять старый
        // способ вставки за отказ от оформления. Явный отказ переживает рестарт.
        let old = Data(#"{"enabled":true,"start":"toggle","retention":300,"insertion":"streaming","dictionaryHints":"Маша"}"#.utf8)
        var migrated = try JSONDecoder().decode(DictationSettings.self, from: old)
        guard migrated.enabled, migrated.start == .toggle, migrated.retention == .fiveMinutes,
              migrated.formatDictation else {
            throw AppError.message("Потеряны настройки диктовки при обновлении.")
        }
        migrated.formatDictation = false
        let saved = try JSONEncoder().encode(migrated)
        guard !String(decoding: saved, as: UTF8.self).contains("dictionaryHints"),
              try !JSONDecoder().decode(DictationSettings.self, from: saved).formatDictation,
              defaults.formatDictation, defaults.retention == .minute,
              defaults.start == .hold, !defaults.enabled,
              defaults.retention.delay(since: 100, now: 130) == 30,
              defaults.retention.delay(since: 130, now: 131) == 59,
              DictationRetention.always.delay(since: 100, now: 130) == nil,
              DictationRetention.immediately.delay(since: 100, now: 130) == 0,
              DictationRetention.fiveMinutes.delay(since: 100, now: 130) == 270,
              DictationRetention.halfHour.delay(since: 100, now: 130) == 1770 else {
            throw AppError.message("Значения по умолчанию или выгрузка модели диктовки неверны.")
        }
        func modifierEvent(code: UInt16, flags: NSEvent.ModifierFlags) -> NSEvent? {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true) else {
                return nil
            }
            event.type = .flagsChanged
            event.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            return NSEvent(cgEvent: event)
        }
        guard let fnDown = modifierEvent(code: UInt16(kVK_Function), flags: .function),
              let fnUp = modifierEvent(code: UInt16(kVK_Function), flags: []),
              let other = modifierEvent(code: UInt16(kVK_Shift), flags: .function),
              DictationShortcut(fnDown)?.title == "Fn",
              DictationShortcut.functionKeyPressed(in: fnDown) == true,
              DictationShortcut.functionKeyPressed(in: fnUp) == false,
              DictationShortcut(other) == nil else {
            throw AppError.message("Назначение горячей клавиши не распознаёт отдельные нажатие и отпускание Fn.")
        }
        guard let commandDown = modifierEvent(code: UInt16(kVK_Command), flags: .command),
              let commandWhileFn = modifierEvent(code: UInt16(kVK_Command), flags: [.command, .function]),
              let fnWhileCommand = modifierEvent(code: UInt16(kVK_Function), flags: [.command, .function]),
              let commandUpWhileFn = modifierEvent(code: UInt16(kVK_Command), flags: .function),
              let fnUpWhileCommand = modifierEvent(code: UInt16(kVK_Function), flags: .command),
              let chord = DictationShortcut(fnWhileCommand), chord.title == "⌘Fn",
              chord.functionChordPressed(in: commandDown) == false,
              chord.functionChordPressed(in: fnWhileCommand) == true,
              chord.functionChordPressed(in: commandWhileFn) == true,
              chord.functionChordPressed(in: commandUpWhileFn) == false,
              chord.functionChordPressed(in: fnUpWhileCommand) == false,
              DictationShortcut(fnDown)?.functionChordPressed(in: fnWhileCommand) == false else {
            throw AppError.message("Горячая клавиша ⌘Fn должна срабатывать при обоих порядках нажатия.")
        }
        var commandFirst = FunctionShortcutAssignment()
        var fnFirst = FunctionShortcutAssignment()
        guard commandFirst.receive(commandDown) == nil, commandFirst.receive(fnWhileCommand) == nil,
              commandFirst.receive(commandUpWhileFn) == nil, commandFirst.receive(fnUp) == chord,
              fnFirst.receive(fnDown) == nil, fnFirst.receive(commandWhileFn) == nil,
              fnFirst.receive(fnUpWhileCommand) == chord else {
            throw AppError.message("Назначение должно запоминать ⌘Fn при обоих порядках нажатия и отпускания.")
        }
        var keys = DictationKeyState()
        guard keys.receive(pressed: true, hold: true, active: false) == .start,
              keys.receive(pressed: true, hold: true, active: Dictation.Phase.starting.canFinishCapture) == nil,
              keys.receive(pressed: false, hold: true, active: Dictation.Phase.starting.canFinishCapture) == .finish,
              keys.receive(pressed: true, hold: false, active: false) == .start,
              keys.receive(pressed: false, hold: false, active: Dictation.Phase.permission.canFinishCapture) == nil,
              keys.receive(pressed: true, hold: false, active: Dictation.Phase.permission.canFinishCapture) == .finish else {
            throw AppError.message("Горячая клавиша диктовки неверно обрабатывает отмену запуска или повторное нажатие.")
        }

        // Полоски следуют за входным звуком, а не за порциями текста.
        // После трёх секунд тишины прежняя речь должна уйти за левый край,
        // хотя сам таймер продолжает учитывать и речь, и тишину.
        let signal = Array(repeating: Float(0.1), count: 4_000)
        // Deliberately use 341-sample callbacks like a resampled 48 kHz
        // input. The pause and the final short frame must agree with the
        // 320-sample Windows and phone fixtures in DictationParity.cjs.
        var microphone = DictationChunker()
        let audio = Array(repeating: Float(0.2), count: 940 * 320)
            + Array(repeating: 0, count: 10 * 320)
            + Array(repeating: 0.2, count: 50 * 320 + 17)
        var blocks = [DictationChunk]()
        audio.withUnsafeBufferPointer { pcm in
            for i in stride(from: 0, to: pcm.count, by: 341) {
                blocks += microphone.appendPCM(UnsafeBufferPointer(rebasing: pcm[i...].prefix(341)))
            }
        }
        blocks += microphone.finishPCM()
        guard blocks.count == 2, blocks[0].samples.count == 302400,
              blocks[0].trailingOverlap == 24000, blocks[1].leadingOverlap == 24000,
              blocks[1].samples.elementsEqual(audio[278400...]) else {
            throw AppError.message("Размер буфера микрофона сдвинул границу диктовки.")
        }
        var probe = DictationChunker()
        _ = signal.withUnsafeBufferPointer { probe.append($0) }
        guard probe.signalHistory.levels.count == 5,
              probe.signalHistory.levels.allSatisfy({ $0 > 0 }) else {
            throw AppError.message("Панель диктовки потеряла уровень входного звука.")
        }
        let pause = Array(repeating: Float.zero, count: 3 * DictationChunker.rate)
        _ = pause.withUnsafeBufferPointer { probe.append($0) }
        guard probe.signalHistory.levels.count == DictationSignal.columns,
              probe.signalHistory.levels.allSatisfy({ $0 == 0 }),
              probe.signalHistory.elapsed == 3.25 else {
            throw AppError.message("Неверная длительность или история сигнала при паузе в диктовке.")
        }

        let quiet = Array(repeating: Float.zero, count: 10_000)
        // Insertion on release keeps hesitation inside one decode so the
        // recognizer can continue the sentence across a pause.
        var chunker = DictationChunker()
        guard signal.withUnsafeBufferPointer({ chunker.append($0) }) == nil,
              quiet.withUnsafeBufferPointer({ chunker.append($0) }) == nil,
              signal.withUnsafeBufferPointer({ chunker.append($0) }) == nil,
              chunker.finish()?.samples == signal + quiet + signal else {
            throw AppError.message("Пауза не должна завершать фразу при вставке после диктовки.")
        }
        // A 150 ms pause near the model limit still chooses a cut in silence.
        // The next window hears the phrase ending and all samples after it.
        let beforePause = Array(repeating: Float(0.1), count: 19 * DictationChunker.rate)
        let shortPause = Array(repeating: Float.zero, count: 2400)
        let afterPause = Array(repeating: Float(0.2), count: DictationChunker.rate)
        guard beforePause.withUnsafeBufferPointer({ chunker.append($0) }) == nil,
              shortPause.withUnsafeBufferPointer({ chunker.append($0) }) == nil,
              let atPause = afterPause.withUnsafeBufferPointer({ chunker.append($0) }),
              let tail = chunker.finish(), atPause.samples.count == beforePause.count + shortPause.count / 2,
              tail.leadingOverlap == atPause.trailingOverlap,
              tail.samples.prefix(tail.leadingOverlap).elementsEqual(atPause.samples.suffix(atPause.trailingOverlap)),
              atPause.samples + tail.samples.dropFirst(tail.leadingOverlap) == beforePause + shortPause + afterPause else {
            throw AppError.message("Граница длинной диктовки потеряла звук на короткой паузе.")
        }
        let continuous = Array(repeating: Float(0.1), count: 344_000)
        // Even when key-up follows the forced split immediately, emit the
        // retained overlap so the recognizer can release its pending words.
        guard let forced = continuous.withUnsafeBufferPointer({ chunker.append($0) }),
              let overlap = chunker.finish(), forced.trailingOverlap == 48_000,
              overlap.leadingOverlap == forced.trailingOverlap, overlap.trailingOverlap == 0,
              forced.samples.suffix(overlap.leadingOverlap).elementsEqual(overlap.samples) else {
            throw AppError.message("Разбиение длинной диктовки потеряло перекрытие при отпускании клавиши.")
        }
    }

    private static func checkFloatingPanels() throws {
        let desktop = NSRect(x: 0, y: 0, width: 1710, height: 980)
        let leftDisplay = NSRect(x: -1440, y: 45, width: 1410, height: 850)
        let badge = NSSize(width: 354, height: 52)
        let dropped = NSRect(x: -1200, y: 420, width: badge.width, height: badge.height)
        let saved = FloatingPanelPosition(frame: dropped, visible: leftDisplay, displayID: "secondary")
        let restored = try JSONDecoder().decode(FloatingPanelPosition.self, from: JSONEncoder().encode(saved))
        let smallerDisplay = NSRect(x: 0, y: 0, width: 640, height: 400)
        for scale in AudioTextScale.allCases {
            let start = NSHostingController(rootView: DictationBadge(phase: .listening, feedback: nil, scale: scale))
            let processing = NSHostingController(rootView: DictationBadge(phase: .recognizing, feedback: nil, scale: scale))
            // При смене состояния сохраняем размеры панели. Иначе при повторном
            // открытии из меню окно с прогрессом сдвинется относительно таймера.
            func captureSize(saving: Bool) -> NSSize {
                let card = CaptureCard(scale: scale, levels: MeterReading(), saving: saving,
                                       percent: saving ? 47 : nil, elapsed: { _ in 38_888 }, hide: {}, stop: {})
                return NSHostingController(rootView: card).view.fittingSize
            }
            guard start.view.fittingSize == processing.view.fittingSize,
                  captureSize(saving: false) == captureSize(saving: true) else {
                throw AppError.message("Размер плавающей панели меняется при распознавании или сохранении.")
            }
            // The start and result use the same visible area, including at the
            // bottom or left edge where resizing would otherwise need clamping.
            for feedback in [Dictation.insertionFailureMessage, Dictation.partialInsertionFailureMessage] {
                let result = NSHostingController(rootView: DictationBadge(
                    phase: .idle, feedback: feedback, scale: scale, recovery: .init(copy: {}, dismiss: {})))
                guard start.view.fittingSize == result.view.fittingSize else {
                    throw AppError.message("Подсказка диктовки меняет размер панели.")
                }
            }
        }
        guard floatingPanelCorner(visible: desktop, size: badge) == NSPoint(x: 1344, y: 968),
              floatingPanelCorner(visible: leftDisplay, size: NSSize(width: 322, height: 52)) == NSPoint(x: -364, y: 883),
              FloatingPanelPosition.defaultPosition.origin(for: badge, in: desktop) == NSPoint(x: 1344, y: 916),
              restored == saved, restored.displayID == "secondary",
              restored.origin(for: badge, in: leftDisplay) == dropped.origin,
              restored.origin(for: badge, in: smallerDisplay) == .zero else {
            throw AppError.message("Неверное положение плавающей панели на рабочем экране.")
        }
    }

    private static func checkMeterCadence() throws {
        var meter = MeterSampler()
        _ = meter.record(0, channel: \.microphone, now: 10)
        let early = meter.record(0.8, channel: \.system, now: 10.1)
        let first = meter.record(0.2, channel: \.microphone, now: 10.21)
        let second = meter.record(0.1, channel: \.system, now: 10.41)
        let numberOnly = meter.record(0.3, channel: \.microphone, now: 10.51)
        let third = meter.record(0.2, channel: \.microphone, now: 10.61)
        guard early == nil, first?.bars.system == 0.8, first?.numbers.system == 0,
              second?.bars.system == 0.1, second?.numbers.system == 0,
              numberOnly?.bars.system == 0.1, numberOnly?.numbers.system == 0.8,
              third?.bars.microphone == 0.3, third?.numbers.system == 0.8 else {
            throw AppError.message("Шкалы и цифры обновляются с неверным интервалом.")
        }
    }

    private static func checkMeetingSuggestions() throws {
        let cases: [(String, String, String?)] = [
            ("com.apple.WebKit.GPU", "", "com.apple.Safari"),
            ("com.apple.avconferenced", "", "com.apple.FaceTime"),
            ("com.google.Chrome.helper", "", "com.google.Chrome"),
            ("com.tdesktop.Telegram.framework.AudioService", "", "com.tdesktop.Telegram"),
            ("org.electron.helper", "/Applications/Yandex.Telemost.app/Contents/MacOS/Telemost",
             "ru.yandex.desktop.telemost"),
            ("org.electron.helper", "/Applications/G-Space.app/Contents/MacOS/G-Space",
             "ru.darkseer.gspace.desktop"),
            ("com.apple.DictationIM", "", nil),
            ("com.apple.MediaRemoteUIService", "", nil),
            ("com.apple.replayd", "", nil),
            ("replayd", "/usr/libexec/replayd", nil),
            ("com.apple.VoiceMemos", "", nil),
            ("ru.audio2txt.macos", "", nil),
        ]
        for (bundle, path, expected) in cases {
            guard MeetingDetector.callApplication(bundle: bundle, path: path) == expected else {
                throw AppError.message("Неверно определён источник звонка: \(bundle).")
            }
        }

        // После сна плеер может возобновить поток раньше звонка и оставить
        // его открытым после отбоя. Он не должен ни открыть свою карточку,
        // ни задержать закрытие карточки FaceTime.
        func candidates(_ bundles: String...) -> [String] {
            bundles.compactMap { MeetingDetector.callApplication(bundle: $0, path: "") }
        }
        let player = "com.apple.MediaRemoteUIService"
        let playback = candidates(player)
        let duringCall = candidates(player, "com.apple.avconferenced")
        var wake = MeetingDetector.Suggestions()
        guard wake.observe(playback, recording: false, now: 0) == nil,
              wake.observe(playback, recording: false, now: 4) == nil,
              wake.observe([], recording: false, now: 6) == nil,
              wake.observe(playback, recording: false, now: 8) == nil,
              wake.observe(duringCall, recording: false, now: 12) == nil,
              wake.observe(duringCall, recording: false, now: 16) == .show("com.apple.FaceTime"),
              wake.observe(playback, recording: false, now: 18) == .dismiss else {
            throw AppError.message("Системный плеер повлиял на подсказку звонка после сна.")
        }

        // Test the clock explicitly: a short capture, a skipped prompt, and a
        // live call that outlasts the card must each leave different state.
        let safari = ["com.apple.Safari"]
        var detector = MeetingDetector.Suggestions()
        guard detector.observe(safari, recording: false, now: 0) == nil,
              detector.observe([], recording: false, now: 2) == nil,
              detector.observe(safari, recording: false, now: 4) == nil,
              detector.observe(safari, recording: false, now: 7.99) == nil,
              detector.observe(safari, recording: false, now: 8) == .show(safari[0]),
              detector.dismiss(),
              detector.observe(safari, recording: false, now: 10) == nil,
              detector.observe([], recording: false, now: 12) == nil,
              detector.observe(safari, recording: false, now: 14) == nil,
              detector.observe(safari, recording: false, now: 18) == .show(safari[0]),
              detector.observe(safari, recording: false, now: 47.99) == nil,
              detector.observe(safari, recording: false, now: 48) == .dismiss,
              detector.observe(safari, recording: false, now: 50) == nil,
              detector.observe([], recording: false, now: 52) == nil,
              detector.observe(safari, recording: true, now: 54) == nil,
              detector.observe(safari, recording: true, now: 58) == nil,
              detector.observe(safari, recording: false, now: 60) == .show(safari[0]),
              detector.observe([], recording: false, now: 62) == .dismiss else {
            throw AppError.message("Подсказка звонка нарушила задержку или повторно открылась в том же звонке.")
        }
    }

    private static func checkRecordingDates(_ text: Transcript, in directory: URL) throws {
        try checkCloudRequests()
        try checkRecordingCards(text)
        try checkSharedSync(text, in: directory)
        try checkTranscriptEditing(in: directory)
        let root = directory.appendingPathComponent("recording-dates")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let owner = "test"
        let link = Item.Remote(id: "old", version: 3, audio: true)
        let original = Item(title: "На Mac", created: Date(timeIntervalSince1970: 1_700_000_000.25),
                            duration: 10, localText: text)
        let cache = Item(title: "Из кабинета", created: Date(timeIntervalSince1970: 1_800_000_000),
                         duration: 10, audioFile: "cabinet.mp3", cabinetTexts: [owner: text],
                         accountScope: owner, links: [owner: link])
        let payload = #"{"id":"old","title":"Тест","duration":10000,"created":1800000000,"version":3,"audio":true"#
        func decode(_ suffix: String) throws -> CloudEntry {
            try JSONDecoder().decode(CloudEntry.self, from: Data((payload + suffix + "}").utf8))
        }
        let legacy = try decode("")
        let missing = try decode(#","needsRecordedAt":true"#)
        let restored = try decode(#","recordedAt":1600000000.75,"needsRecordedAt":false"#)
        guard original.missingDate(for: legacy) == nil, original.missingDate(for: restored) == nil,
              original.missingDate(for: missing) == 1_700_000_000.25,
              cache.recordedAt == nil, cache.missingDate(for: missing) == nil else {
            throw AppError.message("Неверно выбран источник даты старой записи.")
        }

        // Старую копию с тем же номером версии нужно переместить по дате
        // без изменения текста. Проверяем и сохранённый порядок после запуска.
        try JSONEncoder().encode([cache, original]).write(to: root.appendingPathComponent("library.json"))
        let library = Library(libraryRoot: root, restoreAccount: false)
        guard cache.needsMetadata(restored, owner: owner) else {
            throw AppError.message("Пропущено обновление даты без изменения версии текста.")
        }
        try library.applyChanges(owner: owner, metadata: [cache.id: restored], documents: [], removed: [])
        let saved = Library(libraryRoot: root, restoreAccount: false)
        guard saved.items.map(\.id) == [original.id, cache.id], let copy = saved.items.last,
              copy.created.timeIntervalSince1970 == 1_600_000_000.75, copy.recordedAt == restored.recordedAt,
              copy.missingDate(for: missing) == nil, copy.cabinetTexts[owner] == text,
              copy.links[owner]?.version == link.version,
              saved.cabinetText(for: copy) == text.withCabinetVersion(link.version) else {
            throw AppError.message("Не обновилась дата копии без изменения версии расшифровки.")
        }

        // В том же пакете есть удаление в кабинете и новая версия
        // локальной записи. Проверяем состояние повторным чтением с диска.
        let edit = CloudEntry(id: "edit", title: "Имя в кабинете", duration: 10000,
                              created: 1_800_000_000, recordedAt: nil, needsRecordedAt: nil,
                              version: 4, audio: false, localId: original.id)
        try saved.applyChanges(owner: owner, metadata: [:],
                               documents: [(original.id, CloudDocument(entry: edit, document: text))],
                               removed: [link.id])
        let updated = Library(libraryRoot: root, restoreAccount: false)
        guard updated.items.count == 2, let detached = updated.items.first(where: { $0.id == cache.id }),
              detached.links[owner] == nil, detached.removedCabinetOwners?.contains(owner) == true,
              detached.audioFile == cache.audioFile, updated.cabinetText(for: detached) == text.withCabinetVersion(3),
              let local = updated.items.first(where: { $0.id == original.id }),
              local.title == original.title, local.localText == text, local.links[owner]?.version == 4 else {
            throw AppError.message("Сверка изменила локальный оригинал или потеряла скачанную копию.")
        }
    }

    private static func checkCloudRequests() throws {
        var requests = CloudTranscriptions()
        let a = UUID()
        let b = UUID()
        let owner = "owner"
        let dictionary = TranscriptionDictionary(spelling: "A = B")
        let start = CloudStartIntent(job: "first", dictionary: dictionary)
        let priced = CloudTranscriptions.Status(job: "first", phase: .ready)
        guard requests.begin(a), !requests.begin(a), requests.begin(b) else {
            throw AppError.message("Одна облачная операция заблокировала другую или запустилась повторно.")
        }
        requests.finish(b)
        requests.setStatus(priced, for: a)
        guard requests.isActive(a), !requests.isActive(b),
              requests.statuses[a] == priced, requests.statuses[b] == nil else {
            throw AppError.message("Облачное состояние записей смешалось.")
        }

        // Старые файлы библиотеки содержат ID задания, но не разрешение на
        // запуск. Снимок словаря нового задания читается после перезапуска.
        var item = Item(title: "Запись", duration: 1)
        item.cloudJobs[owner] = "old-job"
        guard item.cloudStart(for: owner) == nil else {
            throw AppError.message("Старое задание получило разрешение на платный запуск.")
        }
        item.authorizeCloudStart(start, for: owner)
        item = try JSONDecoder().decode(Item.self, from: JSONEncoder().encode(item))
        guard item.cloudStart(for: owner) == start, item.cloudStart(for: "different-owner") == nil else {
            throw AppError.message("После перезапуска потерялся снимок запуска или граница аккаунта.")
        }
        item.cloudStarts?[owner] = nil
        guard item.cloudStart(for: owner) == nil, item.cloudJobs[owner] == start.job else {
            throw AppError.message("Проверка после попытки запуска потеряла ID или разрешила второй платный запрос.")
        }
        item.authorizeCloudStart(start, for: owner)
        item.clearCloudJob(for: owner)
        guard item.cloudStart(for: owner) == nil, item.cloudStarts?[owner] == nil else {
            throw AppError.message("Завершённое задание оставило разрешение на запуск.")
        }
        requests.finish(a)
        guard !requests.hasActiveRequests else { throw AppError.message("Облачная операция заблокировала синхронизацию.") }
    }

    private static func checkRecordingCards(_ text: Transcript) throws {
        let owner = "owner"
        var item = Item(title: "Без текста", duration: 5, audioFile: "mix.m4a", sourceAccountID: owner)
        guard item.includedInSync(for: owner, automatic: true, includeRecordings: true),
              !item.includedInSync(for: owner, automatic: true),
              !item.includedInSync(for: "different", automatic: false, includeRecordings: true) else {
            throw AppError.message("Карточка попала в неподдерживаемый режим или другой аккаунт.")
        }
        let card = CloudEntry(id: "card", title: item.title, duration: 5000,
                              created: 1_700_000_000, recordedAt: 1_700_000_000, needsRecordedAt: nil,
                              version: 0, audio: false, localId: item.id, hasTranscript: false,
                              recordingSource: "macOS")
        item.apply(.init(entry: card, document: nil), owner: owner)
        guard item.links[owner]?.hasTranscript == false, item.recordingSource == "macOS",
              item.cabinetTexts[owner] == nil, item.audioFile == "mix.m4a",
              !item.includedInSync(for: owner, automatic: true, includeRecordings: true) else {
            throw AppError.message("Карточка потеряла исходное аудио или стала пустой расшифровкой.")
        }
        item.cloudJobs[owner] = "attempt"
        var readyCard = card
        readyCard.hasTranscript = true
        readyCard.transcriptionJobId = "attempt"
        item.apply(.init(entry: readyCard, document: text), owner: owner)
        guard item.links[owner]?.id == card.id, item.cabinetTexts[owner] == text,
              item.cloudJobs[owner] == nil, item.transcriptionSavedAt != nil else {
            throw AppError.message("Результат облачного задания не заполнил исходную карточку.")
        }
    }

    private static func checkSharedSync(_ text: Transcript, in directory: URL) throws {
        let root = directory.appendingPathComponent("shared-sync")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let owner = "a"
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        var item = Item(title: "До отправки", duration: 5, audioFile: "local.m4a", localText: text)
        item.beginUpload(owner: owner)
        guard item.includedInSync(for: owner, automatic: true),
              !item.includedInSync(for: "b", automatic: true),
              !item.includedInSync(for: "b", automatic: false) else {
            throw AppError.message("Запись попала в очередь другого аккаунта.")
        }
        item.title = "После отправки"
        item.enqueue(owner) { $0.title = "После отправки" }
        let sent = item.pendingEdits![owner]!
        // Та же очередь нужна и при выключенном таймере. Проверяем отмену
        // до первой отправки и сохранение более новой команды после ответа.
        item.setTrashDate(old, account: owner)
        var undo = item
        undo.setTrashDate(nil, account: owner)
        undo.acknowledge(.init(trash: .move(old)), owner: owner)
        guard undo.trashedAt == nil, undo.trashExpiresAt == nil,
              undo.pendingEdits?[owner]?.trash == .restore else {
            throw AppError.message("Ответ на удаление отменил восстановление.")
        }
        var remote = CloudEntry(id: "server", title: "До отправки", duration: 5000,
                                created: old.timeIntervalSince1970, recordedAt: nil, needsRecordedAt: nil,
                                version: 1, audio: false, localId: item.id, documentVersion: 0)
        // The previous document may be synchronized between quote and start.
        var awaitingPrice = item
        awaitingPrice.cloudJobs[owner] = "later"
        awaitingPrice.apply(.init(entry: remote, document: text), owner: owner)
        guard awaitingPrice.cloudJobs[owner] == "later" else {
            throw AppError.message("Синхронизация потеряла задание другой версии записи.")
        }
        item.apply(.init(entry: remote, document: text), owner: owner)
        guard item.title == "После отправки", item.trashedAt == old, item.sourceAccountID == owner else {
            throw AppError.message("Привязка по localId потеряла правки после сбоя отправки.")
        }
        item.acknowledge(sent, owner: owner)
        guard item.pendingEdits?[owner]?.trash == .move(old), item.pendingEdits?[owner]?.title == nil else {
            throw AppError.message("Ответ переименования отменил более позднее удаление.")
        }
        // Reload the index after a long offline period. A restore on another
        // device must be applied before deleting the original on this Mac.
        item.acknowledge(.init(trash: .move(old)), owner: owner)
        try JSONEncoder().encode([item]).write(to: root.appendingPathComponent("library.json"))
        let library = Library(libraryRoot: root, restoreAccount: false)
        library.applyTrashRetention(now: old.addingTimeInterval(2 * Item.trashLifetime))
        remote.documentVersion = 2
        try library.applyChanges(owner: owner, metadata: [:],
                                 documents: [(item.id, CloudDocument(entry: remote, document: text))], removed: [])
        guard let restored = library.visibleItems.first, restored.audioFile == item.audioFile,
              restored.sharedTrashOwner == nil, restored.trashExpiresAt == nil else {
            throw AppError.message("Не восстановилась запись из общей корзины.")
        }
        let restore = try LibraryEdit(trash: .restore).body(version: 3)
        let rename = try sent.body(version: 3)
        guard (try JSONSerialization.jsonObject(with: restore) as? [String: Any])?["trashedAt"] is NSNull,
              (try JSONSerialization.jsonObject(with: rename) as? [String: Any])?["trashedAt"] == nil else {
            throw AppError.message("Переименование изменило корзину.")
        }
        let merged = AccountPreferences(textSize: "large").overlay(on: .init(revision: 5, theme: "dark"), base: .init())
        guard merged == AccountPreferences(revision: 5, theme: "dark", textSize: "large") else {
            throw AppError.message("Не объединены параллельные изменения разных настроек.")
        }
    }

    private static func checkRetention(_ text: Transcript, in directory: URL) throws {
        let root = directory.appendingPathComponent("retention")
        let now = Date()
        let old = Calendar.current.date(byAdding: .day, value: -8, to: now)!
        let expired = Item(title: "Старая запись", duration: 240, audioFile: "mix.m4a",
                           localText: text, transcriptionSavedAt: old)
        let legacy = Item(title: "Без даты расшифровки", duration: 240, audioFile: "import.wav", localText: text)
        let pending = Item(title: "Без расшифровки", duration: 240, audioFile: "import.wav", transcriptionSavedAt: old)
        let cabinet = Item(title: "Копия из кабинета", duration: 240, audioFile: "cabinet.mp3",
                           localText: text, transcriptionSavedAt: old)
        let originals = [expired, legacy, pending, cabinet]
        for item in originals {
            let folder = root.appendingPathComponent(item.id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent(item.audioFile!))
            if item.id == expired.id {
                for track in ["microphone.caf", "system.caf"] { try Data([2]).write(to: folder.appendingPathComponent(track)) }
            }
        }
        try JSONEncoder().encode(originals).write(to: root.appendingPathComponent("library.json"))
        let model = Library(libraryRoot: root, restoreAccount: false)
        model.applyAudioRetention(.never, now: now)
        guard model.items.filter({ $0.audioFile != nil }).count == originals.count else {
            throw AppError.message("Режим «Никогда не удалять» изменил библиотеку.")
        }
        model.applyAudioRetention(.sevenDays, now: now)
        let saved = model.items.first { $0.id == expired.id }
        let remaining = model.items.filter { $0.id != expired.id }
        let retired = root.appendingPathComponent(expired.id.uuidString)
        guard saved?.audioFile == nil, saved?.localText == text, saved?.audioCleanup == nil,
              remaining.allSatisfy({ $0.audioFile != nil }),
              remaining.first(where: { $0.id == legacy.id })?.transcriptionSavedAt == now,
              try FileManager.default.contentsOfDirectory(atPath: retired.path).isEmpty else {
            throw AppError.message("Проверка срока хранения аудио не прошла.")
        }
    }

    private static func checkRemoval(_ text: Transcript, in directory: URL) throws {
        let root = directory.appendingPathComponent("library")
        let item = Item(title: "Проверка удаления", duration: 240, audioFile: "import.wav", localText: text,
                        links: ["test-owner": .init(id: "test-job", version: 1, audio: false)])
        let recording = root.appendingPathComponent(item.id.uuidString)
        try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)
        let copiedAudio = recording.appendingPathComponent("import.wav")
        let original = directory.appendingPathComponent("original.wav")
        try Data([1, 2, 3]).write(to: original)
        try FileManager.default.copyItem(at: original, to: copiedAudio)
        try JSONEncoder().encode([item]).write(to: root.appendingPathComponent("library.json"))
        var library = Library(libraryRoot: root, restoreAccount: false)
        library.removeFromMac(item.id)
        guard library.visibleItems.isEmpty, library.undoRemoval == item.id,
              library.recentlyRemoved.first?.id == item.id,
              FileManager.default.fileExists(atPath: copiedAudio.path) else {
            throw AppError.message("Не удалось обратимо убрать запись из библиотеки.")
        }
        library = Library(libraryRoot: root, restoreAccount: false)
        library.restoreRecording(item.id)
        guard library.visibleItems.first?.localText == text, library.recentlyRemoved.isEmpty else {
            throw AppError.message("Недавно удалённая запись потерялась после перезапуска.")
        }
        library.removeFromMac(item.id)
        library.eraseRecording(item.id)
        library = Library(libraryRoot: root, restoreAccount: false)
        guard library.visibleItems.isEmpty, library.recentlyRemoved.isEmpty,
              library.items.first?.links["test-owner"]?.id == "test-job",
              library.items.first?.localText == nil,
              !FileManager.default.fileExists(atPath: copiedAudio.path),
              FileManager.default.fileExists(atPath: original.path) else {
            throw AppError.message("Окончательное удаление нарушило границы локальной копии.")
        }
    }

    private static func checkTrashRetention(_ text: Transcript, in directory: URL) throws {
        let root = directory.appendingPathComponent("trash-retention")
        let now = Date()
        let sevenDays: TimeInterval = 7 * 24 * 60 * 60
        var fresh = Item(title: "Новая запись", duration: 10, audioFile: "import.wav",
                         localText: text, links: ["test-owner": .init(id: "saved-in-cabinet", version: 1, audio: true)])
        fresh.moveToTrash(at: now.addingTimeInterval(-sevenDays))
        let legacy = Item(title: "Из прежней версии", duration: 10, audioFile: "import.wav",
                          localText: text, trashedAt: now.addingTimeInterval(-30 * 24 * 60 * 60))
        let active = Item(title: "Активная запись", duration: 10, audioFile: "import.wav", localText: text)

        for item in [fresh, legacy, active] {
            let folder = root.appendingPathComponent(item.id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent("import.wav"))
        }
        try JSONEncoder().encode([fresh, legacy, active]).write(to: root.appendingPathComponent("library.json"))

        var model = Library(libraryRoot: root, restoreAccount: false)
        model.applyTrashRetention(now: now.addingTimeInterval(-1))
        let legacyDeadline = now.addingTimeInterval(sevenDays - 1)
        guard model.recentlyRemoved.count == 2,
              model.recentlyRemoved.first(where: { $0.id == legacy.id })?.trashExpiresAt == legacyDeadline else {
            throw AppError.message("Срок удаления не выдержан или старой записи не дано семь дней.")
        }

        model = Library(libraryRoot: root, restoreAccount: false)
        model.applyTrashRetention(now: now)
        let tombstone = model.items.first { $0.id == fresh.id }
        guard tombstone?.erasedAt != nil, tombstone?.localText == nil,
              tombstone?.links["test-owner"]?.id == "saved-in-cabinet",
              !FileManager.default.fileExists(atPath: root.appendingPathComponent(fresh.id.uuidString).path),
              model.recentlyRemoved.first?.trashExpiresAt == legacyDeadline,
              model.visibleItems.map(\.id) == [active.id] else {
            throw AppError.message("Через семь дней нужно удалить только просроченную копию с Mac.")
        }
        model.restoreRecording(legacy.id)
        model.applyTrashRetention(now: legacyDeadline)
        guard let restored = model.visibleItems.first(where: { $0.id == legacy.id }),
              restored.localText == text, restored.trashExpiresAt == nil,
              FileManager.default.fileExists(atPath: root.appendingPathComponent(legacy.id.uuidString).path) else {
            throw AppError.message("Восстановленная запись попала под очистку корзины.")
        }
    }

    private static func checkCopyTranscriptFile(_ input: Transcript, in directory: URL) throws {
        let library = directory.appendingPathComponent("Export Library", isDirectory: true)
        let model = Library(libraryRoot: library, restoreAccount: false)
        let id = UUID()
        let recording = library.appendingPathComponent(id.uuidString)
        let copies = recording.appendingPathComponent("Clipboard", isDirectory: true)
        let target = copies.appendingPathComponent("Встреча.txt")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        func pastedFiles() -> [URL]? {
            clipboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        }

        // Text-only cabinet entries start without a recording directory.
        let first = TranscriptExport(input, title: "Встреча", includeSpeakers: true, includeTimes: true)
        model.copyTranscriptFile(first, for: id, clipboard: clipboard)
        guard clipboard.types?.contains(.fileURL) == true, pastedFiles() == [target],
              clipboard.string(forType: .string) == nil,
              let file = pastedFiles()?.first,
              try String(contentsOf: file, encoding: .utf8) == first.plainText else {
            throw AppError.message("Буфер обмена должен содержать TXT-файл с выбранными настройками экспорта.")
        }

        // Повторное копирование обновляет содержимое по тому же пути,
        // даже если изменились только настройки экспорта.
        let updated = TranscriptExport(input, title: first.title, includeSpeakers: false, includeTimes: false)
        model.copyTranscriptFile(updated, for: id, clipboard: clipboard)
        guard pastedFiles() == [target],
              try String(contentsOf: target, encoding: .utf8) == updated.plainText else {
            throw AppError.message("Повторное копирование должно обновить тот же TXT.")
        }

        // После переименования в буфер попадает новое имя без разделителей
        // пути. Менять можно только копию TXT, даже если рядом лежит аудио.
        let audio = recording.appendingPathComponent("mix.m4a")
        let audioBytes = Data([1, 2, 3])
        try audioBytes.write(to: audio)
        let renamed = TranscriptExport(input, title: " План/май:итоги\n2026 ", includeSpeakers: true, includeTimes: false)
        let newTarget = copies.appendingPathComponent("План май итоги 2026.txt")
        model.copyTranscriptFile(renamed, for: id, clipboard: clipboard)
        guard pastedFiles() == [newTarget],
              try FileManager.default.contentsOfDirectory(atPath: copies.path) == [newTarget.lastPathComponent],
              try String(contentsOf: newTarget, encoding: .utf8) == renamed.plainText,
              try Data(contentsOf: audio) == audioBytes else {
            throw AppError.message("При копировании TXT после переименования должно использоваться новое имя записи.")
        }

        let unnamed = TranscriptExport(input, title: " /:\n ", includeSpeakers: false, includeTimes: false)
        let fallback = copies.appendingPathComponent("Расшифровка.txt")
        model.copyTranscriptFile(unnamed, for: id, clipboard: clipboard)
        guard pastedFiles() == [fallback], try String(contentsOf: fallback, encoding: .utf8) == unnamed.plainText else {
            throw AppError.message("Для пустого имени нужен запасной вариант «Расшифровка.txt».")
        }

        // Block just the destination directory. A failed save must not put
        // a reference to a nonexistent file into the user's clipboard.
        let invalid = UUID()
        try Data().write(to: library.appendingPathComponent(invalid.uuidString))
        model.copyTranscriptFile(first, for: invalid, clipboard: clipboard)
        guard pastedFiles() == [fallback], model.failure != nil else {
            throw AppError.message("Неудачная запись TXT заменила содержимое буфера обмена.")
        }
    }

    private static func checkPlaybackSlider(in directory: URL) throws {
        final class Player: LibraryAudioPlayer {
            var seeks: [Double] = []
            var currentTime = 0.0 { didSet { seeks.append(currentTime) } }
            let duration = 30.0
            var isPlaying = false
            func play() -> Bool { isPlaying = true; return true }
            func pause() { isPlaying = false }
            func stop() { isPlaying = false }
        }

        let root = directory.appendingPathComponent("scrub")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let item = Item(title: "Перемотка", duration: 30, audioFile: "sample.wav")
        try JSONEncoder().encode([item]).write(to: root.appendingPathComponent("library.json"))
        let player = Player()
        let library = Library(libraryRoot: root, restoreAccount: false, makePlayer: { _ in player })

        // Три одинаковых жеста до первого запуска, во время проигрывания
        // и после явной паузы. Даже с тиком таймера декодер трогаем один раз.
        for (index, resume) in [false, true, false].enumerated() {
            if index > 0 { library.play(item) }
            let target = Double(index + 1) * 5.25
            library.editPlaybackPosition(item, editing: true)
            library.setPlaybackPosition(item, time: target - 1)
            library.setPlaybackPosition(item, time: target)
            library.updatePlaybackClock()
            guard !player.isPlaying, !library.playing, player.seeks.count == index,
                  library.position == target else {
                throw AppError.message("При перемотке звук не остановился или сбилась позиция ползунка.")
            }
            library.editPlaybackPosition(item, editing: false)
            guard player.seeks.count == index + 1, player.currentTime == target,
                  library.playing == resume, player.isPlaying == resume else {
                throw AppError.message("После перемотки изменилась позиция или состояние воспроизведения.")
            }
        }

        // Клавиатура и таймкод работают сразу. При смене записи во время
        // жеста отпускание старого ползунка не должно возобновлять звук.
        library.setPlaybackPosition(item, time: 20)
        guard player.currentTime == 20, !player.isPlaying else {
            throw AppError.message("Пошаговая перемотка нарушила паузу.")
        }
        library.seek(item, time: 24, autoplay: true)
        guard player.isPlaying, player.currentTime == 24 else {
            throw AppError.message("Не сработал переход по таймкоду.")
        }
        // Изменение выделения в списке и его снятие должны остановить
        // активный плеер, даже если пользователь не трогал ползунок.
        for next: UUID? in [UUID(), nil] {
            library.selected = next
            guard !player.isPlaying, !library.playing, library.position == 0 else {
                throw AppError.message("При выходе из записи продолжает играть звук.")
            }
            library.selected = item.id
            library.seek(item, time: 24, autoplay: true)
        }
        library.editPlaybackPosition(item, editing: true)
        library.setPlaybackPosition(item, time: 28)
        library.selected = nil
        library.editPlaybackPosition(item, editing: false)
        guard !player.isPlaying, player.currentTime == 24, library.position == 0 else {
            throw AppError.message("После смены записи возобновилась предыдущая.")
        }
    }

    private static func checkReadingParagraphs() throws {
        // Один и тот же заголовок у разных людей не должен скрыть смену
        // говорящего. Проверяем ещё и срез, который начинается не с нуля.
        let document = Transcript(speakers: ["a": "Имя", "b": "Имя"], cues: [
            .init(start: 0, end: 15_000, speaker: "a", text: "Говорил с "),
            .init(start: 15_021, end: 18_000, speaker: "a", text: " ним."),
            .init(start: 18_000, end: 19_000, speaker: "a", text: "«Закончил?»"),
            .init(start: 19_000, end: 20_000, speaker: "a", text: "Ещё"),
            .init(start: 23_000, end: 24_000, speaker: "a", text: "слово"),
            .init(start: 27_001, end: 28_000, speaker: "a", text: "После паузы"),
            .init(start: 28_000, end: 29_000, speaker: "b", text: "Ответ"),
            .init(start: 29_000, end: 30_000, speaker: nil, text: "Раз"),
            .init(start: 30_000, end: 31_000, speaker: nil, text: "Два")
        ])
        let rows = document.readingParagraphs
        guard rows.map(\.text) == ["Говорил с ним.", "«Закончил?»", "Ещё слово", "После паузы", "Ответ", "Раз", "Два"],
              rows.map(\.start) == [0, 18_000, 19_000, 27_001, 28_000, 29_000, 30_000],
              rows.flatMap(\.cues) == document.cues,
              rows[0].cues.map(\.start) == [0, 15_021],
              rows[2].cues.map(\.start) == [19_000, 23_000] else {
            throw AppError.message("Неверные границы реплик или потеряны таймкоды.")
        }

        // У ручной версии должны сохраниться оба интервала даже при
        // совпадении текста с автоматически полученной расшифровкой.
        let edited = document.withCabinetVersion(1)
        let manualExport = TranscriptExport(edited, title: "Тест", includeSpeakers: false, includeTimes: true)
        guard edited.readingParagraphs.map(\.start) == document.cues.map(\.start),
              edited.joinedCues == document.cues, manualExport.plainText.contains("[00:00:15.021]"),
              document.withCabinetVersion(0).joinedCues == document.joinedCues else {
            throw AppError.message("Не сохранилась ручная разбивка из кабинета.")
        }

        // Объединяем по идентификатору до применения настройки показа имён.
        // Вложенный интервал не должен сокращать длительность всей фразы.
        let overlap = Transcript(speakers: document.speakers, cues: [
            .init(start: 500, end: 4_000, speaker: "a", text: "Длинная"),
            .init(start: 2_000, end: 3_000, speaker: "a", text: "фраза.")
        ])
        guard overlap.joinedCues == [.init(start: 500, end: 4_000, speaker: "a", text: "Длинная фраза.")],
              document.joinedCues.map(\.start) == rows.map(\.start) else {
            throw AppError.message("Неверные границы объединённых фраз.")
        }
        let export = TranscriptExport(document, title: "Тест", includeSpeakers: false, includeTimes: true)
        let srt = String(decoding: try export.data(for: .srt), as: UTF8.self)
        let vtt = String(decoding: try export.data(for: .vtt), as: UTF8.self)
        let json = try JSONSerialization.jsonObject(with: export.data(for: .json)) as? [String: Any]
        let cues = json?["cues"] as? [[String: Any]]
        guard srt.hasPrefix("1\n00:00:00,000 --> 00:00:18,000\nГоворил с ним.\n\n2\n00:00:18,000"),
              vtt.hasPrefix("WEBVTT\n\n1\n00:00:00.000 --> 00:00:18.000\nГоворил с ним.\n\n2\n00:00:18.000"),
              export.plainText.hasPrefix("[00:00:00.000] Говорил с ним.\n\n[00:00:18.000]"),
              cues?.count == rows.count, cues?.first?["end_ms"] as? Int == 18_000 else {
            throw AppError.message("В экспорт вернулись технические разрывы фразы.")
        }
    }

    private static func checkExport(_ input: Transcript) throws {
        let title = "Пилотная встреча"
        let export = TranscriptExport(input, title: title, includeSpeakers: true, includeTimes: true)
        func check(_ condition: Bool, _ subject: String) throws {
            if !condition { throw AppError.message("Не прошла проверка экспорта \(subject).") }
        }

        let plain = String(decoding: try export.data(for: .txt), as: UTF8.self)
        try check(plain.contains("[00:00:00.000] Первый: Реплика 1") && plain.contains("Реплика 120"), "TXT")
        let doc = try NSAttributedString(data: export.data(for: .docx),
                                         options: [.documentType: NSAttributedString.DocumentType.officeOpenXML],
                                         documentAttributes: nil)
        try check(doc.string.contains("Первый: Реплика 1") && doc.string.contains("Реплика 120"), "DOCX")
        let pdf = PDFDocument(data: try export.data(for: .pdf))
        try check((pdf?.pageCount ?? 0) > 1 && pdf?.string?.contains("Реплика 120") == true, "PDF")
        let srt = String(decoding: try export.data(for: .srt), as: UTF8.self)
        try check(srt.hasPrefix("1\n00:00:00,000 --> 00:00:01,000") && srt.contains("\n120\n"), "SRT")
        let vtt = String(decoding: try export.data(for: .vtt), as: UTF8.self)
        try check(vtt.hasPrefix("WEBVTT\n\n1\n00:00:00.000 --> 00:00:01.000") && vtt.contains("\n120\n"), "VTT")

        let literal = Transcript.Cue(start: 3_600_001, end: 3_601_001, speaker: nil, text: " =1+1; \"текст\" <тег>")
        let noSpeakers = TranscriptExport(.init(speakers: input.speakers, cues: input.cues + [literal]),
                                         title: title, includeSpeakers: false, includeTimes: false)
        let csv = String(decoding: try noSpeakers.data(for: .csv), as: UTF8.self)
        try check(csv.hasPrefix("\u{FEFF}Начало;Конец;Говорящий;Текст") &&
                  csv.contains("01:00:00.001;01:00:01.001;\"\";\"' =1+1; \"\"текст\"\" <тег>\"") &&
                  !csv.contains("Первый"), "CSV")
        let json = try JSONSerialization.jsonObject(with: noSpeakers.data(for: .json)) as? [String: Any]
        let rows = json?["cues"] as? [[String: Any]]
        try check(json?["title"] as? String == title && rows?.count == 121 &&
                  rows?.first?["speaker"] is NSNull && rows?.last?["start_ms"] as? Int == literal.start, "JSON")
    }
}

extension SelfTest {
    // All requests below are simulated by real Codable responses. Exercise
    // the persisted outbox and model, without account access, audio or TCC.
    static func checkTranscriptEditing(in directory: URL) throws {
        func check(_ value: Bool, _ step: String) throws {
            if !value { throw AppError.message("Редактор расшифровки – " + step) }
        }
        let root = directory.appendingPathComponent("transcript-edit")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let owner = "author"
        let raw = Transcript(speakers: ["a": "Анна", "b": "Иван"], cues: [
            .init(start: 0, end: 1000, speaker: "a", text: "Я говорил"),
            .init(start: 1000, end: 2000, speaker: "a", text: "с ним."),
            .init(start: 2200, end: 3300, speaker: "b", text: "В 10?")
        ])
        let base = raw.editable
        let split = try base.split(0, at: 9)
        try check(split.joinedCues.count == 3 && split.joiningNext(0).matches(base), "разделение и объединение")
        let timed = try split.retimed(0, from: "00:00.125", to: "00:00:00,750", duration: 4000)
        try check(timed.cues[0].start == 125 && timed.cues[0].end == 750, "точные таймкоды")
        try check((try? split.retimed(1, from: "00:03", to: "00:05", duration: 4000)) == nil, "границы времени")
        let merged = timed.mergingSpeakers(["b"], into: "a")
        try check(merged.cues.allSatisfy { $0.speaker == "a" } && merged.speakers.count == 1, "говорящие")
        let first = Item(title: "Проверка", duration: 4, localText: raw)
        let path = root.appendingPathComponent("library.json")
        try JSONEncoder().encode([first]).write(to: path)
        let library = Library(libraryRoot: root, restoreAccount: false)
        library.editTranscript(first, key: "", document: split, typing: true)
        library.flushTyping()
        let reopened = Library(libraryRoot: root, restoreAccount: false)
        guard var row = reopened.activeItem, let working = row.workingText("") else {
            throw AppError.message("Не восстановлена правка после перезапуска.")
        }
        try check(working.joinedCues == split.cues && row.history("").original?.cues == base.cues, "автосохранение")
        let srt = try TranscriptExport(working, title: row.title, includeSpeakers: true, includeTimes: true).data(for: .srt)
        try check(String(decoding: srt, as: UTF8.self).contains("3\n"), "экспорт ручной разбивки")
        func result(_ doc: Transcript, revision: Int, version: Int? = nil) -> CloudDocument {
            CloudDocument(entry: CloudEntry(id: "server", title: "Встреча", duration: 4000, created: 1,
                recordedAt: nil, needsRecordedAt: nil, version: version ?? revision, audio: false,
                localId: first.id, documentVersion: revision, hasTranscript: true), document: doc.withCabinetVersion(0))
        }

        row.beginUpload(owner: owner)
        var legacyServer = row
        legacyServer.apply(result(base, revision: 0), owner: owner, sent: split)
        try check(legacyServer.sendableEdit(owner)?.document?.cues == split.cues, "повтор после старого PUT")
        row.apply(result(split, revision: 1), owner: owner, sent: split)
        try check(row.sendableEdit(owner) == nil && row.history(owner).original?.cues == base.cues, "первая синхронизация")
        var legacy = first
        legacy.links[owner] = .init(id: "server", version: 1, audio: false, documentVersion: 1)
        legacy.cabinetTexts[owner] = base
        try check(legacy.legacyAlternative(owner) == nil, "служебные поля не создают версии")
        legacy.cabinetTexts[owner] = split
        try check(legacy.legacyAlternative(owner) != nil, "разные старые результаты")

        let ours = split.replacing(0, with: .init(start: split.cues[0].start, end: split.cues[0].end, speaker: "a", text: "Мы говорили"))
        let theirs = split.replacing(2, with: .init(start: 2200, end: 3300, speaker: "b", text: "В 11?"))
        legacy.apply(result(split, revision: 1, version: 2), owner: owner)
        legacy.writeText(ours, key: owner)
        try check(legacy.legacyAlternative(owner)?.cues == base.cues, "старый текст после получения данных и начала правки")
        var interrupted = first
        interrupted.beginUpload(owner: owner)
        interrupted.writeText(ours, key: owner)
        let retry = interrupted.firstUpload(owner)
        try check(retry.edited && retry.text?.cues == ours.cues, "повторная отправка после правки берёт актуальный текст")
        interrupted.apply(result(base, revision: 0), owner: owner, sent: raw)
        try check(interrupted.workingText(owner)?.cues == ours.cues && interrupted.history(owner).conflict != true,
                  "правки во время первого обмена")
        var offline = first
        offline.writeText(ours, key: "")
        offline.apply(result(theirs, revision: 1), owner: owner)
        try check(offline.history(owner).conflict == true && offline.workingText(owner)?.cues == ours.cues,
                  "первая синхронизация двух разных правок")
        row.writeText(ours, key: owner)
        let sent = row.sendableEdit(owner)!
        let body = try JSONSerialization.jsonObject(with: sent.body(version: 1)) as! [String: Any]
        try check(body["edited"] as? Bool == true && body["version"] as? Int == 1, "протокол первой правки")
        var race = row
        race.writeText(theirs, key: owner)
        race.apply(result(ours, revision: 2), owner: owner, sent: sent.document)
        try check(race.workingText(owner)?.cues == theirs.cues && race.sendableEdit(owner)?.baseDocumentVersion == 2,
                  "ответ не заменяет ввод")
        row.apply(result(theirs, revision: 2), owner: owner, sent: sent.document)
        let combined = row.workingText(owner)!
        try check(combined.cues[0] == ours.cues[0] && combined.cues[2] == theirs.cues[2] &&
                  row.sendableEdit(owner)?.baseDocumentVersion == 2, "разные реплики")
        let overlap = theirs.replacing(0, with: .init(start: split.cues[0].start, end: split.cues[0].end, speaker: "b", text: "Они говорили"))
        row.apply(result(overlap, revision: 3), owner: owner, sent: combined)
        row = try JSONDecoder().decode(Item.self, from: JSONEncoder().encode(row))
        try check(row.history(owner).disputed == [0] && row.sendableEdit(owner) == nil &&
                  row.workingText(owner)?.cues == combined.cues, "сохранение конфликта")
        row.enqueue(owner) { $0.title = "Переименовано" }
        try check(row.sendableEdit(owner)?.title != nil && row.sendableEdit(owner)?.document == nil, "независимая отправка названия")
        try check(row.editorKey("second") != owner && row.sendableEdit("second") == nil, "смена аккаунта")
        row.writeText(combined.joiningNext(0), key: owner)
        try check(row.history(owner).disputed == nil && row.history(owner).conflict == true, "смещение реплик")
        row.offerRecognition(raw, key: owner)
        try check(row.history(owner).preview?.cues == base.cues && row.workingText(owner)?.cues != base.cues, "повтор на Mac")
        var preview = result(overlap, revision: 3)
        preview.preview = theirs
        row.cloudJobs[owner] = "second-run"
        row.apply(preview, owner: owner)
        try check(row.history(owner).preview?.cues == theirs.cues && row.cloudJobs[owner] == nil &&
                  row.links[owner]?.id == "server", "повтор в облаке")
        race.apply(result(theirs, revision: 3), owner: owner)
        try check(race.sendableEdit(owner) == nil && race.workingText(owner)?.cues == theirs.cues, "потерянный ответ")
        race.apply(result(overlap, revision: 4), owner: owner)
        try check(race.workingText(owner)?.cues == overlap.cues, "изменение с сайта")
    }
}
