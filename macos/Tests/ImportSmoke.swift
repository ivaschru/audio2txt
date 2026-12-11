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
        print("Audio import accepts real M4A and CAF with a misleading extension.")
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
