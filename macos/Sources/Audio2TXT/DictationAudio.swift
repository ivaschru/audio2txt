import AVFoundation
import Foundation

/// Capture and segment only the microphone. Audio travels in memory from the
/// input tap to this chunker and then to the Python worker's stdin.
final class DictationCapture {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var active = true
    private var chunker = DictationChunker()
    private let onChunk: (DictationChunk) -> Void

    init(onChunk: @escaping (DictationChunk) -> Void) { self.onChunk = onChunk }

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: mono) else {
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
            var consumed = false
            // The input block may be called more than once for the same tap.
            // Supplying each buffer once preserves timing across resampling.
            repeat {
                let status = converter.convert(to: output, error: nil) { _, flag in
                    flag.pointee = consumed ? .noDataNow : .haveData
                    if consumed { return nil }
                    consumed = true
                    return incoming
                }
                guard status != .error, let channel = output.floatChannelData?[0] else { return }
                let samples = UnsafeBufferPointer(start: channel, count: Int(output.frameLength))
                if let chunk = self.chunker.append(samples) { self.emit(chunk) }
                if status != .haveData { break }
            } while output.frameLength > 0
        }

        do { try engine.start() }
        catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    func stop(flush: Bool, finished: @escaping () -> Void = {}) {
        // Remove the tap before draining, and enqueue its last chunk after
        // earlier chunks on the same queue so text stays in spoken order.
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock()
        active = false
        if flush, let tail = chunker.finish() { emit(tail) }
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

struct DictationChunker {
    static let rate = 16_000
    private static let leadingFrames = rate / 4
    private static let pauseFrames = rate * 3 / 5
    private static let limitFrames = rate * 20
    private static let shortPauseFrames = rate * 12 / 100
    private static let pauseSearchFrames = rate * 2
    private static let overlapHalfFrames = rate * 3 / 2
    private var leading: [Float] = []
    private var speech: [Float] = []
    private var silenceFrames = 0
    private var lastPause: Int?
    private var leadingOverlap = 0

    mutating func append(_ samples: UnsafeBufferPointer<Float>) -> DictationChunk? {
        guard !samples.isEmpty else { return nil }
        // Keep a quarter-second before each onset so a quiet initial consonant
        // survives the pause boundary. Shorter gaps also provide a safe cut
        // for long chunks near the model's normal decode window.
        let rmsSquared = samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count)
        let signal = rmsSquared >= 0.000009
        if speech.isEmpty && !signal {
            leading.append(contentsOf: samples)
            if leading.count > Self.leadingFrames {
                leading.removeFirst(leading.count - Self.leadingFrames)
            }
            return nil
        }
        if speech.isEmpty {
            speech = leading
            leading.removeAll(keepingCapacity: true)
        }
        speech.append(contentsOf: samples)
        silenceFrames = signal ? 0 : silenceFrames + samples.count
        if silenceFrames >= Self.pauseFrames { return finish() }
        if silenceFrames >= Self.shortPauseFrames { lastPause = speech.count - silenceFrames / 2 }
        guard speech.count >= Self.limitFrames else { return nil }
        if let pause = lastPause, pause >= Self.limitFrames - Self.pauseSearchFrames {
            // Reuse a nearby pause and carry the already captured suffix into
            // the next chunk. The split in silence needs no audio overlap.
            return split(at: pause, overlap: 0)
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
