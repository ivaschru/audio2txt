import AVFoundation
import Foundation

@main
struct ImportSmoke {
    static func main() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let caf = directory.appendingPathComponent("audio.caf")
        let wrongName = directory.appendingPathComponent("recorder.m4a")
        let m4a = directory.appendingPathComponent("audio.m4a")
        try writeAAC(to: caf)
        try files.copyItem(at: caf, to: wrongName)
        try writeAAC(to: m4a)
        let cafInfo = try await AudioImport.inspect(caf)
        let wrongInfo = try await AudioImport.inspect(wrongName)
        let m4aInfo = try await AudioImport.inspect(m4a)
        guard wrongInfo.fileExtension == "caf", cafInfo.fileExtension == "caf", m4aInfo.fileExtension == "m4a",
              abs(wrongInfo.duration - cafInfo.duration) < 0.001, abs(m4aInfo.duration - 0.5) < 0.01 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Renaming in the library should also work for the native player.
        guard abs(try AVAudioPlayer(contentsOf: caf).duration - wrongInfo.duration) < 0.001 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try await checkVideoUpload(in: directory, audio: m4a)
        print("Audio import accepts M4A, CAF and sends only the first audio track from video.")
    }

    @MainActor
    private static func checkVideoUpload(in directory: URL, audio: URL) async throws {
        // Моделируем отправку локальным замыканием. Никакой сети и реальных
        // файлов пользователя. Обычному M4A не нужна повторная конвертация.
        let original = try await AudioImport.withUploadAudio(from: audio) { $0 }
        guard original == audio else { throw CocoaError(.fileReadCorruptFile) }
        let silent = directory.appendingPathComponent("silent.mov")
        let movie = directory.appendingPathComponent("two-tracks.mov")
        try await writeVideo(to: silent)
        do {
            try await AudioImport.withUploadAudio(from: silent) { _ in
                throw CocoaError(.fileReadCorruptFile)
            }
        } catch AudioImport.ExtractionError.noAudio {}

        // Первую дорожку оставляем полной, вторую укорачиваем вдвое. Если
        // выбрать вторую по ошибке, проверка продолжительности даст сбой.
        let composition = AVMutableComposition()
        let videoFile = AVURLAsset(url: silent)
        let audioFile = AVURLAsset(url: audio)
        // AVAssetTrack не удерживает родительский AVAsset во время вставки.
        defer { withExtendedLifetime((videoFile, audioFile)) {} }
        let video = try await videoFile.loadTracks(withMediaType: .video).first!
        let sound = try await audioFile.loadTracks(withMediaType: .audio).first!
        for (track, ticks) in [(video, 2), (sound, 2), (sound, 1)] {
            let copy = composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)!
            let range = CMTimeRange(start: .zero, duration: CMTime(value: Int64(ticks), timescale: 4))
            try copy.insertTimeRange(range, of: track, at: .zero)
        }
        let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
        try await exporter.export(to: movie, as: .mov)
        let bytes = try Data(contentsOf: movie)
        guard try await AVURLAsset(url: movie).loadTracks(withMediaType: .audio).count == 2 else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let sent = try await AudioImport.withUploadAudio(from: movie) { file in
            let asset = AVURLAsset(url: file)
            guard file.pathExtension == "m4a",
                  try await asset.loadTracks(withMediaType: .video).isEmpty,
                  try await asset.loadTracks(withMediaType: .audio).count == 1,
                  abs(try await asset.load(.duration).seconds - 0.5) < 0.05 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return file
        }
        var failed: URL?
        do {
            try await AudioImport.withUploadAudio(from: movie) { file in
                failed = file
                throw URLError(.notConnectedToInternet)
            }
        } catch URLError.notConnectedToInternet {}
        guard let failed, !FileManager.default.fileExists(atPath: failed.path),
              !FileManager.default.fileExists(atPath: sent.path), try Data(contentsOf: movie) == bytes else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func writeVideo(to url: URL) async throws {
        // Два синтетических кадра без аудиодорожки. Генератор использует только
        // AVFoundation и одинаково запускается локально и в macOS CI.
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        var frame: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &frame)
        guard let frame,
              adaptor.append(frame, withPresentationTime: .zero),
              adaptor.append(frame, withPresentationTime: CMTime(value: 1, timescale: 2)) else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    private static func writeAAC(to url: URL) throws {
        let output = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
        ])
        let pcm = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 24_000)!
        pcm.frameLength = 24_000
        // The fixture tests container metadata independently of speech.
        for channel in 0..<2 {
            pcm.floatChannelData![channel].update(repeating: 0, count: Int(pcm.frameLength))
        }
        try output.write(from: pcm)
    }
}
