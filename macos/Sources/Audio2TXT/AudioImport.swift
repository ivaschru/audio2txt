import AVFoundation
import Foundation

struct AudioImport {
    let duration: TimeInterval
    let fileExtension: String

    static func inspect(_ url: URL) async throws -> Self {
        let fileExtension = url.pathExtension.lowercased()
        do {
            let duration = try await AVURLAsset(url: url).load(.duration).seconds
            return Self(duration: duration, fileExtension: fileExtension)
        } catch {
            // Some recorders write Core Audio Format but give the file an .m4a
            // extension. AVURLAsset chooses its reader by name; AVAudioFile can
            // read the actual CAF header. Preserve its bytes with a .caf suffix.
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard fileExtension != "caf", try handle.read(upToCount: 4) == Data("caff".utf8) else {
                throw error
            }
            let file = try AVAudioFile(forReading: url)
            return Self(duration: Double(file.length) / file.fileFormat.sampleRate, fileExtension: "caf")
        }
    }
}
