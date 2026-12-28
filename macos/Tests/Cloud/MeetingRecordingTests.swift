import AppKit
import AVFoundation
import CoreAudio
import XCTest
@testable import Audio2TXT

// Подменяем только аппаратные входы. Часы, пересчёт частоты, запись CAF,
// сведение и сохранение M4A проходят тем же путём, что и на встрече.
final class MeetingRecordingTests: XCTestCase {
    func testMeetingSourcesUseHardwareClockAndNeverGuessFromFileNames() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("mix.m4a")
        let clocks = [TrackSnapshot(filename: "system.caf", time: 100),
                      TrackSnapshot(filename: "microphone.caf", time: 100.055)]
        try JSONEncoder().encode(clocks).write(to: folder.appendingPathComponent("tracks.json"))
        try Data([0]).write(to: folder.appendingPathComponent("microphone.caf"))
        XCTAssertNil(EngineLocalServer.meetingOffsets(for: audio))
        try Data([0]).write(to: folder.appendingPathComponent("system.caf"))
        XCTAssertEqual(EngineLocalServer.meetingOffsets(for: audio), [55, 0])
        XCTAssertNil(EngineLocalServer.meetingOffsets(for: folder.appendingPathComponent("import.m4a")))
    }

    private final class Input: MeetingInput {
        var receive: Receive?
        var changed: (() -> Void)?
        var starts = 0
        var stops = 0
        var failAt = 0
        var didStart: (() -> Void)?

        func start(receive: @escaping Receive, changed: @escaping () -> Void) throws {
            starts += 1
            if starts == failAt { throw AppError.message("Устройство отключено") }
            self.receive = receive
            self.changed = changed
            didStart?()
        }

        func stop() {
            receive = nil
            changed = nil
            stops += 1
        }

        // Воспроизводим реальный срок жизни аппаратного буфера. После
        // возврата вызывающего кода в нём уже могут быть другие данные.
        func send(at seconds: Double, level: Float, stereo: Bool = false, rate: Double = 48_000,
                  size: AVAudioFrameCount? = nil, right: Float? = nil) throws {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                channels: stereo ? 2 : 1, interleaved: stereo))
            let frames = size ?? AVAudioFrameCount(rate / 10)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let data = try XCTUnwrap(buffer.floatChannelData?[0])
            let count = Int(frames * format.channelCount)
            data.update(repeating: level, count: count)
            if stereo, let right {
                for i in stride(from: 1, to: count, by: 2) { data[i] = right }
            }
            let copy = try XCTUnwrap(Self.copyPCM(buffer.audioBufferList, format: format))
            try XCTUnwrap(receive)(copy, AVAudioTime.hostTime(forSeconds: seconds))
            data.update(repeating: 0, count: count)
        }

        // При звонке вместо моно Mac может выдать три входа без разметки
        // динамиков. Подаём тон по очереди на каждый вход и на все вместе.
        func sendArray(at seconds: Double, format: AVAudioFormat, active: Int?) throws {
            let frames = AVAudioFrameCount(format.sampleRate / 10)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for channel in 0..<Int(format.channelCount) {
                for frame in 0..<Int(frames) {
                    let tone = Float(0.3 * sin(2 * .pi * 1_000 * Double(frame) / format.sampleRate))
                    channels[channel][frame * buffer.stride] = active == nil || active == channel ? tone : 0
                }
            }
            let copy = try XCTUnwrap(Self.copyPCM(buffer.audioBufferList, format: format))
            try XCTUnwrap(receive)(copy, AVAudioTime.hostTime(forSeconds: seconds))
        }
    }

    private final class Power {
        var events = [Bool]()
        func acquire() -> () -> Void {
            events.append(true)
            return { self.events.append(false) }
        }
    }

    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let mic = Input()
    private let output = Input()
    private let power = Power()

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func recorder() -> Recorder {
        Recorder(directory: directory, microphone: mic, system: output, preventSleep: power.acquire)
    }

    private func samples(_ name: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: directory.appendingPathComponent(name))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(file.length)))
        var values = [Float]()
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            values += UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData?[0]),
                                          count: Int(buffer.frameLength))
        }
        return values
    }

    func testDisplaySleepAndWakeLeaveBothTracksRunning() async throws {
        let capture = recorder()
        try await capture.start()
        XCTAssertEqual(power.events, [true])
        // Три одинаковых интервала до, во время и после сна дисплея.
        // Уведомления отправляем только в процессе теста, экран CI не гасим.
        for i in 0..<3 {
            if i > 0 {
                let event = i == 1 ? NSWorkspace.screensDidSleepNotification : NSWorkspace.screensDidWakeNotification
                NSWorkspace.shared.notificationCenter.post(name: event, object: nil)
            }
            let time = 1_000 + Double(i) / 10
            try mic.send(at: time, level: 0.15)
            try output.send(at: time + 0.025, level: 0.35, stereo: true)
        }
        let result = try await capture.finish { _ in }
        XCTAssertEqual(power.events, [true, false])
        XCTAssertEqual(mic.starts, 1)
        XCTAssertEqual(output.starts, 1)
        XCTAssertEqual(output.stops, 1)
        XCTAssertEqual(mic.stops, 1)
        XCTAssertEqual(result.duration, 0.325, accuracy: 0.001)
        for (name, value) in [("microphone.caf", Float(0.15)), ("system.caf", Float(0.35))] {
            let pcm = try samples(name)
            XCTAssertEqual(pcm.count, 14_400)
            for i in [2_400, 7_200, 12_000] where i < pcm.count {
                XCTAssertEqual(pcm[i], value, accuracy: 0.002)
            }
        }
        XCTAssertGreaterThan(try samples("mix.m4a").count, 14_400)
    }

    func testRightChannelAndFractionalBlocks() async throws {
        // Тон идёт только справа. Размер блока 512 при 44,1 кГц даёт
        // нецелое число кадров на 48 кГц. Накопленного сдвига быть не должно.
        let capture = recorder()
        try await capture.start()
        let rate = 44_100.0
        for index in 0..<400 {
            try output.send(at: 10 + Double(index * 512) / rate, level: 0, stereo: true,
                            rate: rate, size: 512, right: 0.4)
        }
        let result = try await capture.finish { _ in }
        let expected = Double(400 * 512) / rate
        XCTAssertEqual(result.duration, expected, accuracy: 2 / 48_000.0)
        let pcm = try samples("system.caf")
        for index in stride(from: 512, to: pcm.count, by: 512) {
            XCTAssertEqual(pcm[index], 0.2, accuracy: 0.005)
        }
    }

    func testReconfigurationKeepsOtherInputAndRejectsOldCallbacks() async throws {
        let capture = recorder()
        try await capture.start()
        try mic.send(at: 10, level: 0.2)
        try output.send(at: 10, level: 0.3, stereo: true)
        let reopened = expectation(description: "Микрофон снова подключён")
        mic.didStart = { reopened.fulfill() }
        let previous = try XCTUnwrap(mic.receive)
        mic.changed?()
        await fulfillment(of: [reopened], timeout: 3)
        let obsolete = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: AudioMixer.format, frameCapacity: 100))
        obsolete.frameLength = 100
        previous(obsolete, AVAudioTime.hostTime(forSeconds: 15))
        try output.send(at: 10.1, level: 0.3, stereo: true)
        try mic.send(at: 10.2, level: 0.2, rate: 24_000)
        let result = try await capture.finish { _ in }
        XCTAssertEqual(result.duration, 0.3, accuracy: 0.003)
        XCTAssertEqual(output.starts, 1)
        XCTAssertEqual(mic.starts, 2)
        XCTAssertEqual(power.events, [true, false])
        let values = try samples("microphone.caf")
        XCTAssertEqual(try XCTUnwrap(values.dropFirst(7_200).first), 0)
        XCTAssertEqual(try XCTUnwrap(values.dropFirst(12_000).first), 0.2, accuracy: 0.002)
    }

    // Проверяем каждый вход отдельно. Если конвертер просто взял первый
    // канал, одинаковый сигнал на всех входах скрыл бы потерю голоса.
    func testDictationPreservesEachInputBeforeResampling() throws {
        for tag in [kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_DiscreteInOrder | 3,
                    kAudioChannelLayoutTag_Unknown | 3] {
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
            let microphone = try MicrophonePCM(format)
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
            input.frameLength = 960
            let channels = try XCTUnwrap(input.floatChannelData)
            let count = Int(format.channelCount)
            for speaker in 0..<count {
                for c in 0..<count {
                    for frame in 0..<960 { channels[c][frame] = c == speaker ? 0.3 : 0 }
                }
                let mono = try microphone.mono(input)
                XCTAssertEqual(mono.format.channelCount, 1)
                XCTAssertEqual(mono.frameLength, input.frameLength)
                XCTAssertEqual(try XCTUnwrap(mono.floatChannelData)[0][959], 0.3 / Float(count), accuracy: 0.0001)
                XCTAssertThrowsError(try microphone.mono(mono))
            }
        }
    }

    func testCallWithDiscreteMicrophoneChannels() async throws {
        try await checkCall(layout: kAudioChannelLayoutTag_DiscreteInOrder | 3, rate: 48_000, interleaved: false)
    }

    func testCallWithUnknownInterleavedMicrophoneChannels() async throws {
        try await checkCall(layout: kAudioChannelLayoutTag_Unknown | 3, rate: 44_100, interleaved: true)
    }

    private func checkCall(layout: AudioChannelLayoutTag, rate: Double, interleaved: Bool) async throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: layout))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                   interleaved: interleaved, channelLayout: layout)
        let capture = recorder()
        try await capture.start()
        try mic.send(at: 10, level: 0.2)
        func reconnectMicrophone() async {
            let reopened = expectation(description: "Смена формата микрофона")
            mic.didStart = { reopened.fulfill() }
            mic.changed?()
            await fulfillment(of: [reopened], timeout: 3)
        }
        await reconnectMicrophone()
        for (index, active) in [0, 1, 2, nil].enumerated() {
            try mic.sendArray(at: 10.1 + Double(index) / 10, format: format, active: active)
        }
        await reconnectMicrophone()
        try mic.send(at: 10.5, level: 0.2)
        // Тишина собеседника не должна маскировать пропажу микрофона в M4A.
        for index in 0..<6 { try output.send(at: 10 + Double(index) / 10, level: 0, stereo: true) }
        let result = try await capture.finish { _ in }
        XCTAssertEqual(result.duration, 0.6, accuracy: 0.001)
        XCTAssertEqual(mic.starts, 3)
        XCTAssertEqual(output.starts, 1)
        let pcm = try samples("microphone.caf")
        let mix = try samples("mix.m4a")
        XCTAssertEqual(pcm.count, 28_800)
        // Смотрим внутри каждого пакета, вдали от границ ресемплера и AAC.
        for (index, expected) in [Float(0.2), 0.1, 0.1, 0.1, 0.3, 0.2].enumerated() {
            let offset = index * 4_800 + 1_800
            let peak = pcm.dropFirst(offset).prefix(1_200).map(abs).max()
            XCTAssertEqual(try XCTUnwrap(peak), expected, accuracy: 0.003, "Пакет \(index)")
            if (1...4).contains(index) {
                XCTAssertGreaterThan(mix.dropFirst(offset).prefix(1_200).map(abs).max() ?? 0, 0.01)
            }
        }
    }

    func testStartupFailureClosesTapWithoutPowerAssertion() async throws {
        mic.failAt = 1
        let capture = recorder()
        do { try await capture.start(); XCTFail("Не заметили отказ микрофона") }
        catch { XCTAssertEqual(error.localizedDescription, "Устройство отключено") }
        XCTAssertNil(output.receive)
        XCTAssertEqual(output.stops, 1)
        XCTAssertTrue(power.events.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testInterruptionReleasesPowerBeforeRecovery() async throws {
        let capture = recorder()
        let failure = expectation(description: "Оповещение о сбое")
        capture.onFailure = { _ in failure.fulfill() }
        output.failAt = 2
        try await capture.start()
        try mic.send(at: 10, level: 0.17)
        output.changed?()
        await fulfillment(of: [failure], timeout: 3)
        XCTAssertEqual(power.events, [true, false])
        XCTAssertNil(mic.receive)
        let result = try await capture.finish { _ in }
        XCTAssertEqual(result.duration, 0.1, accuracy: 0.001)
        XCTAssertEqual(power.events, [true, false])
    }

    func testEmptyMeetingReleasesPowerEvenIfSavingFails() async throws {
        let capture = recorder()
        try await capture.start()
        do { _ = try await capture.finish { _ in }; XCTFail("Пустая встреча") } catch {}
        XCTAssertEqual(power.events, [true, false])
    }

    @MainActor
    func testProbeTracksRightChannelAndClearsSilenceOnDismiss() async throws {
        let input = Input()
        var peaks = [Float]()
        let task = Task {
            try await MeetingSystemAudio.probe(input: input) { peak in
                peaks.append(peak)
                if peaks.count == 1 { try? input.send(at: 0, level: 0, stereo: true, right: 0.5) }
                if peaks.count == 3 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { try await task.value } catch is CancellationError {}
        XCTAssertEqual(peaks, [0, 0.5, 0])
        XCTAssertEqual(input.starts, 1)
        XCTAssertEqual(input.stops, 1)
        XCTAssertNil(input.receive)
    }

    func testSystemAudioConfigurationAndPermissionErrors() throws {
        let tap = MeetingSystemAudio.description()
        XCTAssertTrue(tap.isPrivate)
        XCTAssertTrue(tap.isExclusive)
        XCTAssertTrue(tap.processes.isEmpty)
        XCTAssertEqual(tap.muteBehavior, .unmuted)
        let config = MeetingSystemAudio.configuration(for: tap.uuid.uuidString)
        XCTAssertEqual(config[kAudioAggregateDeviceIsPrivateKey] as? Bool, true)
        XCTAssertEqual(config[kAudioAggregateDeviceTapAutoStartKey] as? Bool, false)
        let taps = try XCTUnwrap(config[kAudioAggregateDeviceTapListKey] as? [[String: Any]])
        XCTAssertEqual(taps.first?[kAudioSubTapUIDKey] as? String, tap.uuid.uuidString)
        XCTAssertThrowsError(try MeetingSystemAudio.check(kAudioDevicePermissionsError, "Доступ")) {
            XCTAssertEqual($0 as? RecordingAccessError, .missing)
        }
        XCTAssertThrowsError(try MeetingSystemAudio.check(kAudioHardwareBadDeviceError, "Устройство")) {
            XCTAssertFalse($0 is RecordingAccessError)
        }
    }
}
