import Foundation
import Sparkle

enum UpdateMode {
    case manual, notify, automatic

    init(checks: Bool, installs: Bool) {
        if !checks { self = .manual }
        else { self = installs ? .automatic : .notify }
    }
}

extension SPUUpdater {
    @MainActor var updateMode: UpdateMode {
        UpdateMode(checks: automaticallyChecksForUpdates, installs: automaticallyDownloadsUpdates)
    }
}

struct UpdateWindowState: Equatable {
    private static let key = "LibraryWindowBeforeExit"
    let showsSettings: Bool
    let wasActive: Bool

    static func save(_ window: Self?, beforeExiting build: String, to defaults: UserDefaults) {
        guard let window else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(["build": build, "showsSettings": window.showsSettings, "wasActive": window.wasActive], forKey: key)
    }

    static func take(afterInstalling build: String, from defaults: UserDefaults) -> Self? {
        let previous = defaults.dictionary(forKey: key)
        // Consume once, even after an ordinary quit or a failed installation.
        defaults.removeObject(forKey: key)
        guard let previousBuild = previous?["build"] as? String, previousBuild != build else { return nil }
        return Self(showsSettings: previous?["showsSettings"] as? Bool ?? false,
                    wasActive: previous?["wasActive"] as? Bool ?? false)
    }
}

enum UpdateSources {
    static let primary = "https://github.com/ivaschru/audio2txt/releases/download/macos-updates"
    static let mirror = "https://audio2txt.ru/audio/assets/macos"

    static func feed(mirrored: Bool) -> String {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return "\(mirrored ? mirror : primary)/appcast-\(architecture).xml"
    }

    static func mirrorCanHelp(with error: Error?) -> Bool {
        guard var failure = error.map({ $0 as NSError }),
              isSparkleDownloadFailure(failure) else { return false }
        // Sparkle wraps the downloader's error for both the feed and DMG.
        // Leave signed-feed, signature, extraction and installer errors on
        // their ordinary paths. A mirror is only a transport alternative.
        while let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError {
            failure = cause
        }
        // Sparkle 2.10.1 represents a non-success HTTP response as a native
        // download error with no underlying URLSession error.
        if isSparkleDownloadFailure(failure) { return true }
        guard failure.domain == NSURLErrorDomain else { return false }
        switch URLError.Code(rawValue: failure.code) {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .dnsLookupFailed, .notConnectedToInternet, .badServerResponse:
            return true
        default:
            return false
        }
    }

    private static func isSparkleDownloadFailure(_ error: NSError) -> Bool {
        error.domain == SUSparkleErrorDomain && error.code == Int(SUError.downloadError.rawValue)
    }
}
