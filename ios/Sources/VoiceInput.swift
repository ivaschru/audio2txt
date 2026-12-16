import Audio2TXTInference
import AVFoundation
import Foundation
import Observation

/// The audio tap runs outside the main actor. Only an explicit Start creates
/// a buffer. In standby even the converter is absent, so earlier speech cannot
/// leak into the next phrase through its filter history.
final class PhraseBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    private var converter: AVAudioConverter?
    private var samples = Data()
    private var failure: Error?

    func begin(_ format: AVAudioFormat) throws {
        try lock.withLock {
            guard let converter = AVAudioConverter(from: format, to: target) else {
                throw AppError.message("Не удалось настроить микрофон для диктовки.")
            }
            self.converter = converter
            samples = Data()
            failure = nil
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard let converter, failure == nil else { return }
            guard converter.inputFormat == buffer.format else {
                failure = AppError.message("Микрофон изменился. Начните диктовку заново.")
                return
            }
            // The converter may request several input buffers per call.
            // Deliver this tap exactly once. A Bluetooth route may also need
            // upsampling, hence the capacity depends on both sample rates.
            let size = ceil(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate)
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: UInt32(size) + 32) else { return }
            var sent = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, available in
                if sent { available.pointee = .noDataNow; return nil }
                sent = true
                available.pointee = .haveData
                return buffer
            }
            if status == .error {
                failure = error ?? AppError.message("Не удалось обработать звук.")
            } else if let channel = output.floatChannelData?[0] {
                samples.append(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            }
        }
    }

    func finish() throws -> Data {
        try lock.withLock {
            defer { converter = nil; samples = Data(); failure = nil }
            if let failure { throw failure }
            return samples
        }
    }
}

/// One actor per microphone session. Inference must not block audio callbacks,
/// keyboard cancellation, app UI or the shared-container heartbeat.
actor PhraseDecoder {
    private let recognizer = A2PhraseRecognizer()

    func decode(_ pcm: Data, dictionary: TranscriptionDictionary) throws -> String {
        try Task.checkCancellation()
        let text = try recognizer.recognize(pcm, models: ModelStore().root, hints: dictionary.hotwords)
        try Task.checkCancellation()
        let cue = Transcript.Cue(start: 0, end: pcm.count / 64, speaker: nil, text: text)
        let document = dictionary.apply(to: Transcript(speakers: [:], cues: [cue]), distinguishSpeakers: false)
        let result = document.cues.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEmpty { throw AppError.message("Речь не распознана. Попробуйте ещё раз.") }
        return result
    }
}

@MainActor @Observable
final class VoiceInput {
    private(set) var active = false
    private(set) var keyboard = false
    private(set) var phase: DictationChannel.Phase = .ready
    private(set) var until = Date()
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var buffer = PhraseBuffer()
    @ObservationIgnored private var channel: DictationChannel?
    @ObservationIgnored private var state = DictationChannel.State(session: UUID())
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var decoder: PhraseDecoder?
    @ObservationIgnored private weak var library: Library?

    // Clean an unclaimed reply after the process was killed. The new
    // session ID also makes any surviving old command unusable.
    init() { DictationChannel.shared?.reset() }

    func start(in library: Library, keyboard: Bool) throws {
        self.library = library
        self.keyboard = keyboard
        state = .init(session: UUID())
        if keyboard {
            guard let shared = DictationChannel.shared else {
                throw AppError.message("Нет доступа к папке клавиатуры.")
            }
            shared.reset()
            try FileManager.default.createDirectory(at: shared.folder, withIntermediateDirectories: true)
            channel = shared
        }
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playAndRecord, mode: .default,
                                  options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
            try audio.setActive(true)
            let device = AVAudioEngine()
            let input = device.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw AppError.message("Микрофон недоступен.")
            }
            let sink = PhraseBuffer()
            buffer = sink
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { data, _ in sink.append(data) }
            engine = device
            try device.start()
            active = true
            decoder = PhraseDecoder()
            if keyboard {
                try idle()
                timer = Task { [weak self] in
                    while !Task.isCancelled {
                        self?.poll()
                        try? await Task.sleep(for: .milliseconds(125))
                    }
                }
            } else {
                try listen(UUID())
            }
        } catch {
            stop()
            throw error
        }
    }

    private func update(_ phase: DictationChannel.Phase) throws {
        state.phase = phase
        state.updated = Date()
        self.phase = phase
        try channel?.publish(state)
    }

    private func idle() throws {
        work?.cancel()
        work = nil
        _ = try? buffer.finish()
        channel?.discardReply()
        state.phrase = nil
        until = Date().addingTimeInterval(10 * 60)
        try update(.ready)
    }

    private func listen(_ id: UUID) throws {
        guard let engine, engine.isRunning else { throw AppError.message("Откройте диктовку заново.") }
        try buffer.begin(engine.inputNode.outputFormat(forBus: 0))
        state.phrase = id
        try update(.listening)
    }

    /// iOS can terminate a keyboard without calling viewWillDisappear.
    /// Its heartbeat bounds the microphone capture in that case. A separate
    /// session timeout stops the input device after ten minutes of inactivity.
    private func poll() {
        guard let channel, active else { return }
        do {
            guard engine?.isRunning == true else { stop(); return }
            if phase == .ready, until <= Date() { stop(); return }
            if let command = channel.command, state.accepts(command) {
                switch command.action {
                case .record: if phase == .ready { try listen(command.phrase) }
                case .finish: if phase == .listening { finish() }
                case .cancel: try idle()
                case .close: stop(); return
                }
            } else if state.phrase != nil {
                try idle()
            }
            if active, Date().timeIntervalSince(state.updated) >= 1 { try update(phase) }
        } catch { fail(error) }
    }

    func finish() {
        guard phase == .listening, let library, let id = state.phrase, let decoder else { return }
        do {
            let pcm = try buffer.finish()
            if !keyboard { releaseMicrophone() }
            try update(.decoding)
            let dictionary = library.dictionary.value
            work = Task { [weak self] in
                let result: Result<String, Error>
                do { result = .success(try await decoder.decode(pcm, dictionary: dictionary)) }
                catch { result = .failure(error) }
                guard let self, !Task.isCancelled, self.state.phrase == id else { return }
                if let channel = self.channel {
                    // Cancellation may already have reached disk between
                    // polling ticks. Only the requesting field can collect.
                    do {
                        guard let cmd = channel.command, cmd.action == .finish, self.state.accepts(cmd) else {
                            try self.idle()
                            return
                        }
                        let message: String
                        let outcome: DictationChannel.Phase
                        switch result {
                        case .success(let text): message = text; outcome = .result
                        case .failure(let error): message = error.localizedDescription; outcome = .failed
                        }
                        try channel.deliver(.init(session: self.state.session, phrase: id, message: message))
                        try self.update(outcome)
                    } catch { self.fail(error) }
                } else {
                    self.stop()
                    switch result {
                    case .success(let text): library.dictation = text
                    case .failure(let error): library.notice = error.localizedDescription
                    }
                }
            }
        } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        stop()
        library?.error = error.localizedDescription
    }

    private func releaseMicrophone() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func stop() {
        timer?.cancel()
        timer = nil
        work?.cancel()
        work = nil
        releaseMicrophone()
        _ = try? buffer.finish()
        channel?.reset()
        channel = nil
        decoder = nil
        state.phrase = nil
        phase = .ready
        active = false
    }
}

#if DEBUG && targetEnvironment(simulator)
extension VoiceInput {
    /// Exercise the real PCM converter and decoder with a synthetic voice.
    /// No microphone permission, user recordings or cloud access are needed.
    @MainActor
    static func smoke(in library: Library) async {
        let voice = library.voice
        let directory = URL.documentsDirectory
        let report = directory.appending(path: "keyboard-smoke.txt")
        let files = DictationChannel(folder: directory.appending(path: "KeyboardTest"))
        defer { voice.stop(); files.reset() }
        do {
            let before = library.items.map(\.id)
            let sample = try AVAudioFile(forReading: directory.appending(path: "voice-test.wav"))
            let pcm = AVAudioPCMBuffer(pcmFormat: sample.processingFormat,
                                       frameCapacity: AVAudioFrameCount(sample.length))!
            try sample.read(into: pcm)
            let buffer = voice.buffer
            buffer.append(pcm)
            let discarded = try buffer.finish()
            precondition(discarded.isEmpty)
            try buffer.begin(pcm.format)
            buffer.append(pcm)
            let bytes = try buffer.finish()
            let decoder = PhraseDecoder()
            let fixed = try await decoder.decode(bytes, dictionary: .init(hints: "", spelling: "проверка = ТЕСТ"))
            guard fixed.contains("ТЕСТ") else { throw AppError.message("Ошибка словаря – " + fixed) }
            do {
                _ = try await decoder.decode(Data(count: 64000), dictionary: .empty)
                throw AppError.message("Тишина распознана как речь")
            } catch AppError.message(let message) where message.hasPrefix("Речь не распознана") {}

            try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
            voice.library = library
            voice.decoder = decoder
            voice.channel = files
            voice.active = true
            voice.keyboard = true
            try voice.idle()
            let session = voice.state.session
            let id = UUID()
            let request = DictationChannel.Command(session: session, phrase: id, action: .record)
            precondition(voice.state.accepts(request))
            precondition(!voice.state.accepts(request, now: Date().addingTimeInterval(5)))
            precondition(!voice.state.accepts(.init(session: UUID(), phrase: id, action: .record)))
            voice.state.phrase = id
            try voice.update(.listening)
            try buffer.begin(pcm.format)
            buffer.append(pcm)
            try files.send(.init(session: session, phrase: id, action: .finish))
            voice.finish()
            await voice.work?.value
            precondition(files.state?.phase == .result)
            precondition(files.take(session: session, phrase: UUID()) == nil)
            let result = files.take(session: session, phrase: id)
            precondition(result?.lowercased().contains("проверка") == true)
            precondition(files.take(session: session, phrase: id) == nil)
            try voice.idle()
            precondition(!voice.state.accepts(.init(session: session, phrase: id, action: .finish)))
            voice.state.phrase = UUID()
            try voice.update(.listening)
            try buffer.begin(pcm.format)
            buffer.append(pcm)
            try voice.idle()
            let cancelled = try buffer.finish()
            precondition(cancelled.isEmpty && voice.phase == .ready)
            voice.stop()
            precondition(files.state == nil && library.items.map(\.id) == before && library.dictation == nil)
            try "PASS".write(to: report, atomically: true, encoding: .utf8)
        } catch {
            try? error.localizedDescription.write(to: report, atomically: true, encoding: .utf8)
        }
    }
}
#endif
