import AppKit
import Accelerate
import AVFoundation
import CoreGraphics
import ScreenCaptureKit

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let value): value }
    }
}

struct RecordingAccess {
    var microphone: AVAuthorizationStatus
    var systemAudio: Bool
    var issue: RecordingAccessError?
    var probeFailure: String?

    var ready: Bool { microphone == .authorized && systemAudio }

    // The passive CoreGraphics value is only an initial hint for the sheet.
    // Once the user requests a check, trust the API used by Recorder. A
    // missing display or a stream error is not evidence of a privacy denial.
    mutating func applySystemProbe(_ result: Result<Void, Error>) {
        issue = nil
        probeFailure = nil
        switch result {
        case .success:
            systemAudio = true
        case .failure(let error):
            systemAudio = false
            if let denied = error as? RecordingAccessError {
                issue = denied
            } else {
                probeFailure = error.localizedDescription
            }
        }
    }

    static var current: Self {
        Self(microphone: AVCaptureDevice.authorizationStatus(for: .audio),
             systemAudio: CGPreflightScreenCaptureAccess())
    }

    @MainActor static func openPrivacySettings(_ pane: String) {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        NSWorkspace.shared.open(url)
    }
}

enum RecordingAccessError: Error {
    case missing
    case restartRequired
}

struct Levels {
    var microphone: Float = 0
    var system: Float = 0
}

struct MeterReading {
    var bars = Levels()
    var numbers = Levels()
}

struct MeterSampler {
    private var reading = MeterReading()
    private var barPeaks = Levels()
    private var numberPeaks = Levels()
    private var nextBarUpdate: TimeInterval = 0
    private var nextNumberUpdate: TimeInterval = 0

    mutating func record(_ peak: Float, channel: WritableKeyPath<Levels, Float>,
                         now: TimeInterval) -> MeterReading? {
        barPeaks[keyPath: channel] = max(barPeaks[keyPath: channel], peak)
        numberPeaks[keyPath: channel] = max(numberPeaks[keyPath: channel], peak)
        let updateBars = now >= nextBarUpdate
        let updateNumbers = now >= nextNumberUpdate
        if updateBars {
            reading.bars = barPeaks
            barPeaks = Levels()
            nextBarUpdate = nextTick(after: now, scheduled: nextBarUpdate, interval: 0.2)
        }
        if updateNumbers {
            reading.numbers = numberPeaks
            numberPeaks = Levels()
            nextNumberUpdate = nextTick(after: now, scheduled: nextNumberUpdate, interval: 0.5)
        }
        return updateBars || updateNumbers ? reading : nil
    }

    private func nextTick(after now: TimeInterval, scheduled: TimeInterval, interval: TimeInterval) -> TimeInterval {
        guard scheduled > 0 else { return now + interval }
        // Keep the cadence anchored to the original schedule when a packet
        // arrives slightly late. A long pause skips missed ticks in one step.
        return scheduled + (floor((now - scheduled) / interval) + 1) * interval
    }
}

struct AudioResult {
    let duration: Double
}

// All track IO and meter state live on queue. Only the main actor starts and
// stops the stream; the callback closures are installed before capture starts.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "ru.audio2txt.capture", qos: .userInitiated)
    private let microphone: Track
    private let system: Track
    let directory: URL
    private var stream: SCStream?
    private var writeError: Error?
    private var meter = MeterSampler()
    var onLevels: ((MeterReading) -> Void)?
    var onFailure: ((Error) -> Void)?

    init(directory: URL) {
        self.directory = directory
        microphone = Track(url: directory.appendingPathComponent("microphone.caf"))
        system = Track(url: directory.appendingPathComponent("system.caf"))
    }

    @MainActor func start() async throws {
        // A negative CoreGraphics preflight can outlive a permission change.
        // ScreenCaptureKit authorizes both the display lookup and stream start.
        let display = try await Self.captureDisplay()
        // This is a system-output recording, including the library player.
        // Decouple the playback mix from ScreenCaptureKit's input by capturing
        // both output channels here and converting to the stored mono track.
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.captureMicrophone = true
        config.sampleRate = 48_000
        config.channelCount = 2

        // ScreenCaptureKit requires a display filter. Register only the two audio
        // outputs, so no frame of the display reaches the application.
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        self.stream = stream
        do {
            try await stream.startCapture()
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw Self.screenAccessError
        }
    }

    // Also used by the setup sheet. Looking up the filter source does not
    // create a stream, register any output or write a recording.
    @MainActor static func captureDisplay() async throws -> SCDisplay {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let display = (content.displays.first { $0.displayID == CGMainDisplayID() } ?? content.displays.first) else {
                throw AppError.message("ScreenCaptureKit не нашёл доступный дисплей.")
            }
            return display
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw screenAccessError
        }
    }

    private static var screenAccessError: RecordingAccessError {
        // ScreenCaptureKit can still reject the old process after System Settings
        // grants access. Only show a restart requirement if macOS reports a grant.
        CGPreflightScreenCaptureAccess() ? .restartRequired : .missing
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0 else { return }
        let track = outputType == .microphone ? microphone : system
        guard writeError == nil else { return }
        do {
            let peak = try track.append(sampleBuffer)
            // The meter accumulates peaks at capture speed. Its numeric and
            // bar windows publish independently, so 200 ms does not delay a 500 ms reading.
            let channel: WritableKeyPath<Levels, Float> = outputType == .microphone ? \.microphone : \.system
            if let reading = meter.record(peak, channel: channel, now: ProcessInfo.processInfo.systemUptime) {
                onLevels?(reading)
            }
        } catch {
            writeError = error
            onFailure?(error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onFailure?(error)
    }

    @MainActor func finish(progress: @escaping @Sendable (Int) -> Void) async throws -> AudioResult {
        // A stream interrupted by macOS can still contain a usable recording.
        // Drain callbacks before closing the files and keep both tracks if mixing fails.
        var stopError: Error?
        do { try await stream?.stopCapture() } catch { stopError = error }
        stream = nil
        let failure = stopError
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    self.microphone.close()
                    self.system.close()
                    let tracks = [self.microphone, self.system].compactMap { $0.snapshot }
                    guard !tracks.isEmpty else {
                        throw self.writeError ?? failure ?? AppError.message("macOS не передала ни одной дорожки.")
                    }
                    // Metadata is written before mixing so a later repair can reproduce the timeline.
                    try JSONEncoder().encode(tracks).write(to: self.directory.appendingPathComponent("tracks.json"),
                                                           options: .atomic)
                    let duration = try AudioMixer.mix(tracks: tracks, directory: self.directory, progress: progress)
                    continuation.resume(returning: AudioResult(duration: duration))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

struct TrackSnapshot: Codable {
    let filename: String
    let time: Double
}

private final class Track {
    let url: URL
    var file: AVAudioFile?
    var firstPTS: Double?
    private var framePosition: AVAudioFramePosition = 0
    private var converter: AVAudioConverter?
    init(url: URL) { self.url = url }

    var snapshot: TrackSnapshot? {
        firstPTS.map { TrackSnapshot(filename: url.lastPathComponent, time: $0) }
    }

    func close() { file = nil }

    func append(_ sample: CMSampleBuffer) throws -> Float {
        let pts = sample.presentationTimeStamp.seconds
        guard pts.isFinite, let stream = sample.formatDescription.flatMap({
            CMAudioFormatDescriptionGetStreamBasicDescription($0)
        }), let format = AVAudioFormat(streamDescription: stream),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)) else {
            throw AppError.message("Не удалось прочитать формат звуковой дорожки.")
        }
        input.frameLength = AVAudioFrameCount(sample.numSamples)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
            frameCount: Int32(sample.numSamples), into: input.mutableAudioBufferList)
        guard status == noErr else { throw AppError.message("Ошибка чтения аудио macOS (\(status)).") }
        let target = AudioMixer.format
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: target)
        }
        guard let converter, let buffer = AVAudioPCMBuffer(pcmFormat: target,
                    frameCapacity: AVAudioFrameCount(ceil(Double(input.frameLength) * target.sampleRate / format.sampleRate)) + 128)
        else { throw AppError.message("Не удалось преобразовать формат записи.") }

        // Each stream has its own format converter. The presentation timestamps
        // come from the same clock, including after a device-format change.
        var supplied = false
        var error: NSError?
        let result = converter.convert(to: buffer, error: &error) { _, flag in
            flag.pointee = supplied ? .noDataNow : .haveData
            defer { supplied = true }
            return supplied ? nil : input
        }
        if result == .error {
            throw error ?? AppError.message("Не удалось преобразовать звук.")
        }
        guard buffer.frameLength > 0 else { return 0 }
        if file == nil {
            file = try AVAudioFile(forWriting: url, settings: target.settings)
            firstPTS = pts
        }
        guard let file, let firstPTS, let values = buffer.floatChannelData?[0] else { return 0 }
        let peak = (0..<Int(buffer.frameLength)).reduce(Float(0)) { max($0, abs(values[$1])) }
        let expected = AVAudioFramePosition(((pts - firstPTS) * target.sampleRate).rounded())
        let slack = AVAudioFramePosition(target.sampleRate * 0.015)
        if expected - framePosition > slack {
            try AudioMixer.pad(file, frames: expected - framePosition)
            framePosition = expected
        }
        if framePosition - expected > slack {
            let overlap = min(Int(framePosition - expected), Int(buffer.frameLength))
            let remaining = Int(buffer.frameLength) - overlap
            guard remaining > 0 else { return peak }
            memmove(values, values.advanced(by: overlap), remaining * MemoryLayout<Float>.stride)
            buffer.frameLength = AVAudioFrameCount(remaining)
        }
        try file.write(from: buffer)
        framePosition += AVAudioFramePosition(buffer.frameLength)
        return peak
    }
}

enum AudioMixer {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    static let block: AVAudioFrameCount = 16_384

    static func pad(_ file: AVAudioFile, frames: AVAudioFramePosition) throws {
        let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block)!
        memset(silence.floatChannelData![0], 0, Int(block) * MemoryLayout<Float>.stride)
        var remaining = frames
        while remaining > 0 {
            silence.frameLength = AVAudioFrameCount(min(remaining, AVAudioFramePosition(block)))
            try file.write(from: silence)
            remaining -= AVAudioFramePosition(silence.frameLength)
        }
    }

    static func mix(tracks: [TrackSnapshot], directory: URL, progress: ((Int) -> Void)? = nil) throws -> Double {
        guard let origin = tracks.map(\.time).min() else {
            throw AppError.message("Запись не содержит звука.")
        }
        let inputs = try tracks.map { snapshot in
            let file = try AVAudioFile(forReading: directory.appendingPathComponent(snapshot.filename))
            let start = AVAudioFramePosition(((snapshot.time - origin) * format.sampleRate).rounded())
            return (file: file, start: start, end: start + file.length)
        }
        let end = inputs.map(\.end).max() ?? 0
        let temporary = directory.appendingPathComponent("mix-incomplete.m4a")
        let destination = directory.appendingPathComponent("mix.m4a")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000]
        do {
            let output = try AVAudioFile(forWriting: temporary, settings: settings)
            let mixed = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block)!
            let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block)!
            let dst = mixed.floatChannelData![0]
            var position: AVAudioFramePosition = 0
            var lastPercent = -1
            var floor: Float = -1
            var ceiling: Float = 1
            // Use fixed-size buffers regardless of meeting length. Offsets preserve
            // silence before a late track starts and after either input disappears.
            while position < end {
                let count = min(AVAudioFramePosition(block), end - position)
                mixed.frameLength = AVAudioFrameCount(count)
                memset(dst, 0, Int(count) * MemoryLayout<Float>.stride)
                for track in inputs {
                    let start = max(position, track.start)
                    let stop = min(position + count, track.end)
                    guard stop > start else { continue }
                    // Set the exact source position every time. On partial
                    // blocks, AVAudioFile's internal converter can read ahead.
                    // An implicit cursor shifts a late track in subsequent blocks.
                    track.file.framePosition = start - track.start
                    try track.file.read(into: input, frameCount: AVAudioFrameCount(stop - start))
                    let src = input.floatChannelData![0]
                    let target = dst.advanced(by: Int(start - position))
                    vDSP_vadd(target, 1, src, 1, target, 1, vDSP_Length(input.frameLength))
                }
                vDSP_vclip(dst, 1, &floor, &ceiling, dst, 1, vDSP_Length(count))
                try output.write(from: mixed)
                position += count
                // Leave 100% to the handoff after the encoder closes the file.
                // Report each percentage at most once to keep the UI responsive.
                let percent = min(99, Int(Double(position) / Double(end) * 100))
                if percent != lastPercent {
                    progress?(percent)
                    lastPercent = percent
                }
            }
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        return Double(end) / format.sampleRate
    }
}
