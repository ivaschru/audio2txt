import Accelerate
import AVFoundation

// Один экземпляр на формат входа. У микрофона нет «главного» канала:
// AVAudioConverter может выбрать только левый вход стереопары, а для
// трёх каналов без схемы динамиков вернуть тишину даже с downmix.
// Сводим каналы до ресемплинга, не меняя частоту и число кадров.
final class MicrophonePCM {
    let source: AVAudioFormat
    let format: AVAudioFormat
    private var scratch: AVAudioPCMBuffer?

    init(_ source: AVAudioFormat) throws {
        self.source = source
        // AVAudioEngine отдаёт Float32. Моно передаём без копирования.
        if source.channelCount > 1, source.commonFormat == .pcmFormatFloat32 {
            guard let mono = AVAudioFormat(standardFormatWithSampleRate: source.sampleRate, channels: 1)
            else { throw AppError.message("Не удалось настроить звук микрофона.") }
            format = mono
        } else {
            format = source
        }
    }

    // Владелец последовательно передаёт результат конвертеру до следующего
    // вызова. Для непрерывной диктовки переиспользуем память между блоками.
    func mono(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        guard input.format == source else {
            throw AppError.message("Микрофон изменился. Начните диктовку заново.")
        }
        let count = Int(source.channelCount)
        guard count > 1, let channels = input.floatChannelData else { return input }
        if scratch == nil || input.frameLength > (scratch?.frameCapacity ?? 0) {
            scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: input.frameLength)
        }
        guard let output = scratch, let samples = output.floatChannelData?[0] else {
            throw AppError.message("Не удалось преобразовать звук микрофона.")
        }
        output.frameLength = input.frameLength
        // Для раздельных каналов шаг равен 1, для чередующихся – их числу.
        // Среднее сохраняет уровень сигнала, общего для всех микрофонов.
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
}
