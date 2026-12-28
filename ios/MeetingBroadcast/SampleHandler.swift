import AVFoundation
import ReplayKit

// Системный процесс вызывает обработчики последовательно. От видеобуферов
// не читаем даже содержимое. Никакой сети и учётной записи у расширения нет.
final class SampleHandler: RPBroadcastSampleHandler {
    private var session: MeetingFile?
    private var converters = [Int: AVAudioConverter]()
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                       channels: 1, interleaved: true)!

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        do { session = try MeetingFile() }
        catch { finishBroadcastWithError(error) }
    }

    override func processSampleBuffer(_ sample: CMSampleBuffer, with type: RPSampleBufferType) {
        guard type == .audioApp || type == .audioMic, let session,
              let description = sample.formatDescription,
              sample.numSamples > 0, sample.presentationTimeStamp.isNumeric else { return }
        do {
            let input = AVAudioFormat(cmAudioFormatDescription: description)
            let channel = type == .audioMic ? 0 : 1
            let frames = AVAudioFrameCount(sample.numSamples)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: frames) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            buffer.frameLength = frames
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
                frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
            guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }

            // Для микрофона и приложения возможны разные частоты. Состояние
            // фильтра переносим между пакетами, кроме смены устройства.
            if converters[channel]?.inputFormat != input {
                let converter = AVAudioConverter(from: input, to: format)
                converter?.primeMethod = .none
                converter?.downmix = input.channelCount > 1
                converters[channel] = converter
            }
            let count = AVAudioFrameCount(ceil(Double(frames) * format.sampleRate / input.sampleRate))
            guard let converter = converters[channel],
                  let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            var consumed = false, failure: NSError?
            let result = converter.convert(to: mono, error: &failure) { _, flag in
                if consumed { flag.pointee = .noDataNow; return nil }
                consumed = true
                flag.pointee = .haveData
                return buffer
            }
            if let failure { throw failure }
            if result == .error { throw CocoaError(.fileReadCorruptFile) }
            try session.write(mono, channel: channel, at: sample.presentationTimeStamp)
        } catch {
            // При потере доступа сохраняем уже записанную часть.
            finish()
            finishBroadcastWithError(error)
        }
    }

    override func broadcastResumed() {
        converters.removeAll()
        session?.resume()
    }

    private func finish() {
        guard let current = session else { return }
        session = nil
        do { try current.finish() }
        catch { finishBroadcastWithError(error) }
    }

    override func broadcastFinished() { finish() }
}

// Синхронизация по PTS, а не по очередности доставки. Пишем непосредственно
// в соответствующий канал WAV. Пропуски остаются тишиной. Не собираем всю
// встречу в памяти и не требуем долгого кодирования после команды «Стоп».
private final class MeetingFile {
    private let folder: URL
    private let file: FileHandle
    private var base: CMTime?
    private var frames = 0
    private var heard = [false, false]
    private let id = UUID()
    private let headerSize = 60

    init() throws {
        let fm = FileManager.default
        guard let group = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.ru.audio2txt.ios")
        else { throw CocoaError(.fileWriteNoPermission) }
        folder = group.appendingPathComponent("Incoming/." + id.uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("Запись встречи.wav")
        try Data(count: headerSize).write(to: path)
        file = try FileHandle(forUpdating: path)
    }

    func resume() { base = nil }

    func write(_ input: AVAudioPCMBuffer, channel: Int, at time: CMTime) throws {
        if base == nil { base = time - CMTime(value: Int64(frames), timescale: 16_000) }
        let origin = Int(CMTimeConvertScale(time - base!, timescale: 16_000, method: .default).value)
        let first = max(0, origin)
        let end = origin + Int(input.frameLength)
        guard end > first else { return }
        guard end <= 21_600 * 16_000 else { throw NSError(domain: "Audio2TXT", code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Запись достигла предела в 6 часов."]) }
        let position = UInt64(headerSize + first * 4)
        let length = (end - first) * 4
        try file.seek(toOffset: position)
        var block = try file.read(upToCount: length) ?? Data()
        block.count = length
        let samples = input.int16ChannelData![0]
        block.withUnsafeMutableBytes { raw in
            let output = raw.bindMemory(to: Int16.self)
            for i in first..<end {
                let sample = samples[i - origin]
                output[2 * (i - first) + channel] = sample.littleEndian
                if sample != 0 { heard[channel] = true }
            }
        }
        try file.seek(toOffset: position)
        try file.write(contentsOf: block)
        frames = max(frames, end)
    }

    func finish() throws {
        let fm = FileManager.default
        if !heard.contains(true) {
            try file.close()
            try fm.removeItem(at: folder)
            throw NSError(domain: "Audio2TXT", code: 1, userInfo:
                [NSLocalizedDescriptionKey: "iPhone не передал звук. Импортируйте запись из приложения встречи."])
        }
        var header = Data()
        func text(_ value: String) { header.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        // Формат общего декодера meeting-wav.mjs. Обычный плеер пропустит
        // пользовательский chunk и воспроизведёт стандартный stereo PCM16.
        text("RIFF"); number(UInt32(frames * 4 + 52)); text("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(2))
        number(UInt32(16_000)); number(UInt32(64_000)); number(UInt16(4)); number(UInt16(16))
        text("a2tx"); number(UInt32(8)); text("mic+sys1data"); number(UInt32(frames * 4))
        try file.seek(toOffset: 0)
        try file.write(contentsOf: header)
        try file.synchronize()
        try file.close()
        if !heard[0] || !heard[1] {
            let title = heard[0] ? "Только микрофон.wav" : "Только звук приложений.wav"
            try fm.moveItem(at: folder.appendingPathComponent("Запись встречи.wav"),
                            to: folder.appendingPathComponent(title))
        }
        // Только завершённая запись видна существующему импортёру. UUID
        // предотвращает повторный импорт после прерывания между копированием
        // и удалением из общей с основным приложением папки.
        try fm.moveItem(at: folder, to: folder.deletingLastPathComponent().appendingPathComponent(id.uuidString))
    }
}
