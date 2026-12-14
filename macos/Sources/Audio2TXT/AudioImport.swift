import AVFoundation
import Foundation

struct AudioImport {
    let duration: TimeInterval
    let fileExtension: String

    enum ExtractionError: LocalizedError {
        case noAudio
        case cannotExport

        var errorDescription: String? {
            switch self {
            case .noAudio: "В файле нет звуковой дорожки. Файл не отправлен."
            case .cannotExport: "Не удалось извлечь звук из видео. Файл не отправлен."
            }
        }
    }

    // Определяем содержимое по дорожкам, а не расширению файла. Для обычного
    // аудио сохраняем исходный формат и контрольную сумму для дозагрузки.
    @MainActor
    static func withUploadAudio<T>(from source: URL, upload: (URL) async throws -> T) async throws -> T {
        let asset = AVURLAsset(url: source)
        // AVAssetTrack не владеет исходным ассетом. Он должен оставаться
        // доступным до завершения экспорта дорожки даже при оптимизации.
        defer { withExtendedLifetime(asset) {} }
        guard let audio = try await asset.loadTracks(withMediaType: .audio).first else {
            throw ExtractionError.noAudio
        }
        if try await asset.loadTracks(withMediaType: .video).isEmpty {
            return try await upload(source)
        }

        // В композиции ровно одна звуковая дорожка. Экспорт всего исходного
        // ассета мог бы смешать несколько языков или дорожку комментариев.
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ExtractionError.cannotExport
        }
        let range = try await audio.load(.timeRange)
        try track.insertTimeRange(range, of: audio, at: .zero)
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw ExtractionError.cannotExport
        }

        // Сервер получает только готовый M4A. При сбое экспорта не переходим
        // к отправке исходника. Убираем и частично созданный файл, и файл
        // завершённой отправки, в том числе при сетевой ошибке или отмене.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: temporary) }
        if #available(iOS 18.0, macOS 15.0, *) {
            try await exporter.export(to: temporary, as: .m4a)
        } else {
            // В iOS 17 export() возвращает управление и при ошибке. Только
            // completed означает, что временный файл можно отправлять.
            exporter.outputURL = temporary
            exporter.outputFileType = .m4a
            await exporter.export()
            guard exporter.status == .completed else {
                throw exporter.error ?? ExtractionError.cannotExport
            }
        }
        return try await upload(temporary)
    }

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
