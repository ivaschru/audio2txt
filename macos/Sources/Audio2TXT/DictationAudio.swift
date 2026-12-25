import AVFoundation
import CoreAudio
import Foundation

/// Capture and segment only the microphone. Audio travels in memory from the
/// input tap to this chunker and then to the Python worker's stdin.
final class DictationCapture {
    struct PreparedInput {
        private let engine: AVAudioEngine
        private let device: AudioDeviceID

        static func prepare() -> Self? {
            // Opening the input node is the costly part of a cold start.
            // Allocate the graph ahead of the shortcut without a tap or start().
            guard let device = defaultDevice() else { return nil }
            let engine = AVAudioEngine()
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else { return nil }
            engine.prepare()
            return Self(engine: engine, device: device)
        }

        func engineForCurrentDevice() -> AVAudioEngine? {
            // Reopen the graph if headphones or another input became the
            // default while we were waiting for the shortcut.
            device == Self.defaultDevice() ? engine : nil
        }

        private static func defaultDevice() -> AudioDeviceID? {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var device = AudioDeviceID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            let status = AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
            )
            return status == noErr && device != kAudioObjectUnknown ? device : nil
        }
    }

    private let engine: AVAudioEngine
    private let lock = NSLock()
    private var configurationObserver: NSObjectProtocol?
    private var active = true
    private var chunker: DictationChunker
    // Во время записи только делим звук по паузам и рисуем уровень.
    // Микрофон и stop() используют один lock. При отмене не отправляем
    // воркеру даже те окна, которые успели заполниться целиком.
    private var recorded: [DictationChunk] = []
    private let onChunk: (DictationChunk) -> Void

    init(engine: AVAudioEngine = AVAudioEngine(), onChunk: @escaping (DictationChunk) -> Void) {
        self.engine = engine
        chunker = DictationChunker()
        self.onChunk = onChunk
    }

    // Снимок читается только таймером открытой панели. Не отправляем
    // каждый аудиобуфер в главный поток и не держим lock во время отрисовки.
    var signal: DictationSignal {
        lock.lock()
        defer { lock.unlock() }
        return chunker.signalHistory
    }

    func start(onInterruption: @escaping (String) -> Void) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let microphone = try MicrophonePCM(format)
        guard format.channelCount > 0, format.sampleRate > 0,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: microphone.format, to: mono) else {
            throw AppError.message("Микрофон недоступен для диктовки.")
        }
        let capacity = AVAudioFrameCount(ceil(2048 * mono.sampleRate / format.sampleRate)) + 128
        let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: capacity)!
        converter.primeMethod = .none

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] incoming, _ in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.active else { return }
            let pcm: AVAudioPCMBuffer
            do { pcm = try microphone.mono(incoming) }
            catch {
                self.active = false
                DispatchQueue.main.async { onInterruption(error.localizedDescription) }
                return
            }
            var consumed = false
            // The input block may be called more than once for the same tap.
            // Supplying each buffer once preserves timing across resampling.
            repeat {
                let status = converter.convert(to: output, error: nil) { _, flag in
                    flag.pointee = consumed ? .noDataNow : .haveData
                    if consumed { return nil }
                    consumed = true
                    return pcm
                }
                guard status != .error, let channel = output.floatChannelData?[0] else {
                    self.active = false
                    DispatchQueue.main.async { onInterruption("Не удалось обработать звук. Повторите диктовку.") }
                    return
                }
                let samples = UnsafeBufferPointer(start: channel, count: Int(output.frameLength))
                self.recorded.append(contentsOf: self.chunker.appendPCM(samples))
                if status != .haveData { break }
            } while output.frameLength > 0
        }

        do { try engine.start() }
        catch {
            input.removeTap(onBus: 0)
            throw error
        }

        // При смене устройства движок может остановиться без последнего
        // буфера. Не оставляем панель в состоянии записи и не вставляем
        // оборванную фразу в редактор.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // Не останавливаем граф синхронно из уведомления Core Audio.
            DispatchQueue.main.async {
                guard let self, self.configurationObserver != nil, !self.engine.isRunning else { return }
                onInterruption("Микрофон изменился. Начните диктовку заново.")
            }
        }
    }

    func stop(flush: Bool, finished: @escaping () -> Void = {}) {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        // Remove the tap before draining, and enqueue its last chunk after
        // earlier chunks on the same queue so text stays in spoken order.
        let running = engine.isRunning
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock()
        // Нажатие «Стоп» может обогнать сообщение об ошибке из tap.
        // Выдавать текст можно только для непрерывной фразы.
        let complete = active && running
        active = false
        if flush && complete {
            recorded.append(contentsOf: chunker.finishPCM())
            for chunk in recorded { emit(chunk) }
        }
        recorded.removeAll()
        DispatchQueue.main.async(execute: finished)
        lock.unlock()
    }

    private func emit(_ chunk: DictationChunk) {
        DispatchQueue.main.async { self.onChunk(chunk) }
    }
}

struct DictationChunk {
    let samples: [Float]
    let leadingOverlap: Int
    let trailingOverlap: Int
}

// Три секунды истории по 50 мс. Уровень берём из уже рассчитанной
// энергии монофонического входа, включая тишину, которую распознаватель
// отбрасывает. Таймер считает принятые отсчёты без повторов на стыках.
struct DictationSignal {
    static let columns = 60
    private static let interval = DictationChunker.rate / 20
    private(set) var levels: [Float] = []
    private var frames = 0
    private var peak: Float = 0
    var elapsed: TimeInterval { Double(frames) / Double(DictationChunker.rate) }

    mutating func append(energy: Float, count: Int) {
        var left = count
        while left > 0 {
            let step = min(left, Self.interval - frames % Self.interval)
            peak = max(peak, energy)
            frames += step
            left -= step
            if frames % Self.interval == 0 {
                if levels.count == Self.columns { levels.removeFirst() }
                levels.append(peak)
                peak = 0
            }
        }
    }
}

struct DictationChunker {
    private(set) var signalHistory = DictationSignal()
    static let rate = 16_000
    private static let leadingFrames = rate / 4
    private static let limitFrames = rate * 20
    private static let shortPauseFrames = rate * 12 / 100
    private static let pauseSearchFrames = rate * 2
    private static let overlapHalfFrames = rate * 3 / 2
    private static let pauseContextFrames = rate * 3 / 2
    private var leading: [Float] = []
    private var speech: [Float] = []
    private var silenceFrames = 0
    private var lastPause: Int?
    private var leadingOverlap = 0
    private var partial: [Float] = []


    // The converter's output size depends on the input device. Measure
    // energy on the same 20 ms grid as Windows and the phone planner,
    // keeping only the unfinished frame between microphone callbacks.
    mutating func appendPCM(_ samples: UnsafeBufferPointer<Float>) -> [DictationChunk] {
        let frame = Self.rate / 50
        var chunks: [DictationChunk] = []
        var input = samples[...]
        if !partial.isEmpty {
            let count = min(input.count, frame - partial.count)
            partial.append(contentsOf: input.prefix(count))
            input = input.dropFirst(count)
            if partial.count == frame {
                if let chunk = partial.withUnsafeBufferPointer({ append($0) }) { chunks.append(chunk) }
                partial.removeAll(keepingCapacity: true)
            }
        }
        while input.count >= frame {
            if let chunk = append(UnsafeBufferPointer(rebasing: input.prefix(frame))) { chunks.append(chunk) }
            input = input.dropFirst(frame)
        }
        partial.append(contentsOf: input)
        return chunks
    }

    mutating func finishPCM() -> [DictationChunk] {
        // The last partial frame can itself reach a cut. Deliver that
        // block before flushing its retained overlap, without zero padding.
        var chunks: [DictationChunk] = []
        if let chunk = partial.withUnsafeBufferPointer({ append($0) }) { chunks.append(chunk) }
        partial.removeAll()
        if let tail = finish() { chunks.append(tail) }
        return chunks
    }

    mutating func append(_ samples: UnsafeBufferPointer<Float>) -> DictationChunk? {
        guard !samples.isEmpty else { return nil }
        // Keep a quarter-second before each onset so a quiet initial consonant
        // survives the pause boundary. Shorter gaps also provide a safe cut
        // for long chunks near the model's normal decode window.
        let rmsSquared = samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count)
        signalHistory.append(energy: rmsSquared, count: samples.count)
        let signal = rmsSquared >= 0.000009
        if !signal && (speech.isEmpty) {
            // After a very long pause, preserve the newest pre-roll so a
            // quiet word onset still precedes the first above-threshold tap.
            leading.append(contentsOf: samples)
            if leading.count > Self.leadingFrames {
                leading.removeFirst(leading.count - Self.leadingFrames)
            }
            return nil
        }
        if speech.isEmpty {
            speech.append(contentsOf: leading)
            leading.removeAll(keepingCapacity: true)
        }
        speech.append(contentsOf: samples)
        silenceFrames = signal ? 0 : silenceFrames + samples.count
        if silenceFrames >= Self.shortPauseFrames { lastPause = speech.count - silenceFrames / 2 }
        guard speech.count >= Self.limitFrames else { return nil }
        if let pause = lastPause, pause >= Self.limitFrames - Self.pauseSearchFrames {
            // With insertion on key release, keep ordinary thinking pauses in
            // the same decode. At the model window's limit, cut in silence and
            // replay only the short phrase ending so punctuation can settle.
            return split(at: pause, overlap: Self.pauseContextFrames)
        }
        // When the speaker continues through the limit, capture half the
        // overlap on the far side of the boundary. Both decodes can then
        // recognize words across it with phonetic context on either side.
        guard speech.count >= Self.limitFrames + Self.overlapHalfFrames else { return nil }
        return split(at: speech.count, overlap: Self.overlapHalfFrames * 2)
    }

    mutating func finish() -> DictationChunk? {
        guard !speech.isEmpty else { return nil }
        return split(at: speech.count, overlap: 0)
    }

    private mutating func split(at end: Int, overlap: Int) -> DictationChunk {
        let chunk = DictationChunk(samples: Array(speech[..<end]),
                                   leadingOverlap: leadingOverlap, trailingOverlap: overlap)
        // Preserve the shared context, or the suffix after an earlier pause.
        // Retaining an overlap-only tail also lets a key release flush text
        // withheld at a forced boundary, even with no new samples after it.
        speech = Array(speech[(end - overlap)...])
        silenceFrames = min(silenceFrames, speech.count)
        lastPause = nil
        leadingOverlap = overlap
        return chunk
    }
}
