import AVFoundation
import Accelerate
import CoreAudio

// У обоих устройств время первого отсчёта выражено в тиках одних и тех же
// аппаратных часов Mac. Время прихода блока в очередь для синхронизации
// не подходит: микрофон обычно отдаёт заметно более длинные блоки.
protocol MeetingInput: AnyObject {
    typealias Receive = (AVAudioPCMBuffer, UInt64) -> Void
    func start(receive: @escaping Receive, changed: @escaping () -> Void) throws
    func stop()
}

extension MeetingInput {
    // В памяти Core Audio данные действительны лишь до возврата из обработчика.
    // Передаём на запись собственную копию. У микрофона каналы могут приходить
    // раздельно, у системного звука – чередоваться в одном буфере.
    static func copyPCM(_ list: UnsafePointer<AudioBufferList>,
                        format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let sources = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let bytesPerFrame = format.streamDescription.pointee.mBytesPerFrame
        guard let first = sources.first, bytesPerFrame > 0, first.mDataByteSize > 0 else { return nil }
        let frames = first.mDataByteSize / bytesPerFrame
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        copy.frameLength = frames
        let targets = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard sources.count == targets.count else { return nil }
        for (source, target) in zip(sources, targets) {
            guard let data = source.mData, let destination = target.mData,
                  source.mDataByteSize == target.mDataByteSize else { return nil }
            memcpy(destination, data, Int(target.mDataByteSize))
        }
        return copy
    }
}

final class MeetingMicrophone: MeetingInput {
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?

    func start(receive: @escaping Receive, changed: @escaping () -> Void) throws {
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AppError.message("Не удалось подключить микрофон. Проверьте устройство ввода Mac.")
        }
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, time in
            guard time.isHostTimeValid,
                  let copy = Self.copyPCM(buffer.audioBufferList, format: buffer.format) else { return }
            receive(copy, time.hostTime)
        }
        self.engine = engine
        try engine.start()
        // При подключении гарнитуры движок может остановить старый граф.
        // Пересобираем его вне уведомления, не трогая захват собеседников.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: nil) { _ in changed() }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    deinit { stop() }
}

final class MeetingSystemAudio: MeetingInput {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioDeviceID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var running = false
    private var formatListener: AudioObjectPropertyListenerBlock?
    // Не опрашиваем устройство синхронно на потоке, в котором Core Audio
    // меняет формат. Удаление подписки использует ту же очередь.
    private static let formatQueue = DispatchQueue(label: "ru.audio2txt.capture.format")

    private static var formatAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat,
                                   mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
    }

    // Проба живёт ровно до закрытия окна. Аудиоблоки не сохраняем и не
    // передаём в UI. Устройство может перестать присылать блоки в тишине,
    // поэтому читаем и обнуляем накопленный пик по таймеру.
    private final class ProbeMeter {
        private let lock = NSLock()
        private var peak: Float = 0
        private var changed = false

        func record(_ buffer: AVAudioPCMBuffer, _: UInt64) {
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            var value: Float = 0
            // Учитываем и правый канал. При чередовании каналов шаг равен
            // их количеству, у отдельных буферов каждого канала он равен 1.
            for index in 0..<Int(buffer.format.channelCount) {
                var maximum: Float = 0
                vDSP_maxmgv(channels[index], vDSP_Stride(buffer.stride), &maximum, vDSP_Length(buffer.frameLength))
                value = max(value, maximum)
            }
            lock.withLock { peak = max(peak, value) }
        }

        func reconfigure() { lock.withLock { changed = true } }

        func read() -> (peak: Float, changed: Bool) {
            lock.withLock {
                defer { peak = 0 }
                return (peak, changed)
            }
        }
    }

    static func probe(input: MeetingInput = MeetingSystemAudio(),
                      update: @MainActor (Float) -> Void) async throws {
        while !Task.isCancelled {
            let meter = ProbeMeter()
            defer { input.stop() }
            try input.start(receive: meter.record, changed: meter.reconfigure)
            try Task.checkCancellation()
            await update(0)
            while true {
                try await Task.sleep(for: .milliseconds(100))
                let reading = meter.read()
                if reading.changed { break }
                await update(reading.peak)
            }
        }
    }

    func start(receive: @escaping Receive, changed: @escaping () -> Void) throws {
        try open(receive: receive, changed: changed)
    }

    static func check(_ status: OSStatus, _ action: String) throws {
        if status == kAudioDevicePermissionsError { throw RecordingAccessError.missing }
        guard status == noErr else { throw AppError.message("\(action) (Core Audio, код \(status)).") }
    }

    static func description() -> CATapDescription {
        // Пустой список исключений сохраняет и воспроизведение из библиотеки.
        // Глобальный tap следует за звуком приложений без привязки к дисплею
        // или конкретному динамику. Разговор в наушниках остаётся слышен.
        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tap.name = "Audio2TXT – звук Mac"
        tap.isPrivate = true
        tap.muteBehavior = .unmuted
        return tap
    }

    static func configuration(for uid: String) -> [String: Any] {
        // Только вход tap. Добавление реального устройства вывода сюда
        // привязало бы запись к подключённым в момент старта наушникам.
        // Не ждём начала воспроизведения: встреча может начаться в тишине.
        [kAudioAggregateDeviceNameKey: "Audio2TXT – запись встречи",
         kAudioAggregateDeviceUIDKey: UUID().uuidString,
         kAudioAggregateDeviceIsPrivateKey: true,
         kAudioAggregateDeviceTapAutoStartKey: false,
         kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: uid,
                                             kAudioSubTapDriftCompensationKey: true] as [String: Any]]]
    }

    private static func inputFormat(of device: AudioDeviceID) throws -> AVAudioFormat {
        var address = formatAddress
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: stream))
        try Self.check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &stream),
                       "Не удалось узнать формат звука Mac")
        guard stream.mSampleRate > 0, stream.mChannelsPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &stream) else {
            throw AppError.message("Не удалось прочитать формат звука Mac.")
        }
        return format
    }

    private func open(receive: Receive?, changed: (() -> Void)?) throws {
        let description = Self.description()
        try Self.check(AudioHardwareCreateProcessTap(description, &tap), "Не удалось подключить звук Mac")
        let config = Self.configuration(for: description.uuid.uuidString)
        try Self.check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &device),
                       "Не удалось создать устройство записи звука Mac")
        let format = try Self.inputFormat(of: device)
        // Захват работает в отдельном потоке Core Audio. Конвертацию,
        // запись файлов и расчёт уровней выполняет очередь Recorder.
        let create = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, data, time, _, _ in
            guard let receive, time.pointee.mFlags.contains(.hostTimeValid),
                  let copy = Self.copyPCM(data, format: format) else { return }
            receive(copy, time.pointee.mHostTime)
        }
        try Self.check(create, "Не удалось подключить обработчик звука Mac")
        try Self.check(AudioDeviceStart(device, proc), "Не удалось начать запись звука Mac")
        running = true
        if let changed {
            // Смена маршрута сама по себе не требует перезапуска общего tap.
            // Обновляем его, только если у входа действительно сменился формат.
            // Уведомление может уже стоять в очереди при остановке. Оно
            // относится к конкретному ID, даже если новый вход уже открыт.
            var address = Self.formatAddress
            let listener: AudioObjectPropertyListenerBlock = { [device] _, _ in
                if (try? Self.inputFormat(of: device)) != format { changed() }
            }
            try Self.check(AudioObjectAddPropertyListenerBlock(device, &address, Self.formatQueue, listener),
                           "Не удалось включить отслеживание формата звука Mac")
            formatListener = listener
        }
    }

    // Каждый шаг открытия может завершиться ошибкой. Освобождаем только уже
    // созданные объекты, начиная с подписки и обработчика, до удаления tap.
    func stop() {
        if let formatListener {
            var address = Self.formatAddress
            AudioObjectRemovePropertyListenerBlock(device, &address, Self.formatQueue, formatListener)
            self.formatListener = nil
        }
        if let proc {
            if running { AudioDeviceStop(device, proc) }
            running = false
            AudioDeviceDestroyIOProcID(device, proc)
            self.proc = nil
        }
        if device != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(device)
            device = AudioDeviceID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit { stop() }
}
