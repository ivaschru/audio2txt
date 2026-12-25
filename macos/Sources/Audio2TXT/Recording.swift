import AppKit
import Accelerate
import AVFoundation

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

    // Право на запись экрана не говорит о доступе к аудио. Проверяем
    // запуск аудиоустройства отдельно от разрешения на микрофон.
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
             systemAudio: false)
    }

    @MainActor static func openPrivacySettings(_ pane: String) {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        NSWorkspace.shared.open(url)
    }
}

enum RecordingAccessError: Error {
    case missing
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

// Открытие устройств, смена формата, уровни и файлы принадлежат одной
// очереди. Потоки Core Audio только передают ей копии буферов. В частности,
// остановка не может закрыть файл в середине обработки очередного блока.
final class Recorder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ru.audio2txt.capture", qos: .userInitiated)
    private let microphone: Track
    private let system: Track
    let directory: URL
    private var writeError: Error?
    private var meter = MeterSampler()
    private let preventSleep: () -> () -> Void
    private var allowSleep: (() -> Void)?
    var onLevels: ((MeterReading) -> Void)?
    var onFailure: ((Error) -> Void)?

    init(directory: URL, microphone: MeetingInput = MeetingMicrophone(),
         system: MeetingInput = MeetingSystemAudio(),
         preventSleep: @escaping () -> () -> Void = Recorder.preventIdleSleep) {
        self.preventSleep = preventSleep
        self.directory = directory
        self.microphone = Track(url: directory.appendingPathComponent("microphone.caf"), input: microphone)
        self.system = Track(url: directory.appendingPathComponent("system.caf"), input: system)
    }

    static func preventIdleSleep() -> () -> Void {
        // Только автоматический сон. Яркостью, блокировкой экрана
        // и ручным переходом в сон по-прежнему управляет macOS.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .idleSystemSleepDisabled, reason: "Audio2TXT – запись встречи")
        return { ProcessInfo.processInfo.endActivity(activity) }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    // Сначала системный запрос, чтобы не писать микрофон,
                    // пока пользователь выбирает разрешение на звук Mac.
                    try self.open(self.system)
                    try self.open(self.microphone)
                    self.allowSleep = self.preventSleep()
                    continuation.resume()
                } catch {
                    self.shutdown()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func open(_ track: Track) throws {
        // После смены входа от прежнего устройства ещё могут прийти
        // уведомления. К одному файлу пишем только из текущего подключения.
        track.generation += 1
        let generation = track.generation
        let isMicrophone = track === microphone
        try track.input.start(receive: { [weak self, weak track] buffer, hostTime in
            guard let self, let track else { return }
            self.queue.async {
                guard self.allowSleep != nil, self.writeError == nil, track.generation == generation else { return }
                do {
                    // Сводим уже скопированный буфер на очереди записи, вне
                    // аппаратного callback. Шкала показывает пик записанного звука.
                    let pcm = isMicrophone ? try AudioMixer.microphonePCM(buffer) : buffer
                    let peak = try track.append(pcm, at: AVAudioTime.seconds(forHostTime: hostTime))
                    let channel: WritableKeyPath<Levels, Float> = isMicrophone ? \.microphone : \.system
                    if let reading = self.meter.record(peak, channel: channel,
                                                       now: ProcessInfo.processInfo.systemUptime) {
                        self.onLevels?(reading)
                    }
                } catch { self.fail(error) }
            }
        }, changed: { [weak self, weak track] in
            guard let self, let track else { return }
            self.queue.async {
                guard self.allowSleep != nil, self.writeError == nil, track.generation == generation else { return }
                track.input.stop()
                do { try self.open(track) } catch { self.fail(error) }
            }
        })
    }

    private func fail(_ error: Error) {
        writeError = error
        shutdown()
        onFailure?(error)
    }

    private func shutdown() {
        microphone.input.stop()
        system.input.stop()
        allowSleep?()
        allowSleep = nil
    }

    deinit {
        // Штатное завершение освобождает запрет сна до сведения дорожек.
        // Владелец также может исчезнуть между стартом и переходом в UI.
        if allowSleep != nil { shutdown() }
    }

    func finish(progress: @escaping @Sendable (Int) -> Void) async throws -> AudioResult {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if self.allowSleep != nil { self.shutdown() }
                self.microphone.close()
                self.system.close()
                do {
                    let tracks = [self.microphone, self.system].compactMap { $0.snapshot }
                    guard !tracks.isEmpty else {
                        throw self.writeError ?? AppError.message("macOS не передала ни одной дорожки.")
                    }
                    // Сохраняем смещения до сведения, чтобы при ошибке можно
                    // было восстановить исходные дорожки вместе с паузами.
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
    private var fractionalFrames = 0.0
    let input: MeetingInput
    var generation = 0

    init(url: URL, input: MeetingInput) {
        self.url = url
        self.input = input
    }

    var snapshot: TrackSnapshot? {
        firstPTS.map { TrackSnapshot(filename: url.lastPathComponent, time: $0) }
    }

    // Сведение сразу читает длину дорожки из заголовка CAF.
    // Обновляем её до открытия файла на чтение.
    func close() {
        file?.close()
        file = nil
    }

    func append(_ input: AVAudioPCMBuffer, at pts: Double) throws -> Float {
        let format = input.format
        let target = AudioMixer.format
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: target)
            // По умолчанию AVAudioConverter берёт только левый канал
            // стереопары. Встреча может звучать только в правом наушнике.
            converter?.downmix = format.channelCount > 1
            converter?.primeMethod = .none
            fractionalFrames = 0
        }
        // При избыточной ёмкости AVAudioConverter может отложить часть
        // последнего пакета до следующего вызова. Запрашиваем точное число
        // кадров, сохраняя дробную часть между блоками (например, 44,1 → 48 кГц).
        let exact = Double(input.frameLength) * target.sampleRate / format.sampleRate + fractionalFrames
        let frames = AVAudioFrameCount(exact)
        fractionalFrames = exact - Double(frames)
        guard let converter, let buffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: frames)
        else { throw AppError.message("Не удалось преобразовать формат записи.") }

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

    // Во время звонка FaceTime вход AVAudioEngine может переключиться с моно
    // на три канала без схемы расположения динамиков. Для такого входа
    // AVAudioConverter с downmix возвращает успешный результат из одних нулей.
    // Сохраняем исходную частоту и число кадров: пересчёт и синхронизацию
    // по hostTime по-прежнему выполняет Track.append.
    static func microphonePCM(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let count = Int(input.format.channelCount)
        guard count > 2, let channels = input.floatChannelData else { return input }
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: input.format.sampleRate, channels: 1),
              let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: input.frameLength),
              let samples = output.floatChannelData?[0] else {
            throw AppError.message("Не удалось преобразовать звук микрофона.")
        }
        output.frameLength = input.frameLength
        // В отдельных буферах шаг равен 1, в чередующемся – числу каналов.
        // Среднее учитывает любой активный вход и не усиливает общий сигнал.
        let step = vDSP_Stride(input.stride)
        let frames = vDSP_Length(input.frameLength)
        vDSP_vadd(channels[0], step, channels[1], step, samples, 1, frames)
        for channel in 2..<count {
            vDSP_vadd(samples, 1, channels[channel], step, samples, 1, frames)
        }
        var gain = 1 / Float(count)
        vDSP_vsmul(samples, 1, &gain, samples, 1, frames)
        return output
    }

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
            defer { output.close() }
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
                    // AVAudioFile иногда отдаёт только целые блоки по 1024
                    // отсчёта. Дочитываем остаток, в том числе на границе
                    // между поздно стартовавшим микрофоном и системным звуком.
                    var cursor = start
                    while cursor < stop {
                        try track.file.read(into: input, frameCount: AVAudioFrameCount(stop - cursor))
                        guard input.frameLength > 0 else { break }
                        let target = dst.advanced(by: Int(cursor - position))
                        vDSP_vadd(target, 1, input.floatChannelData![0], 1, target, 1, vDSP_Length(input.frameLength))
                        cursor += AVAudioFramePosition(input.frameLength)
                    }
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
