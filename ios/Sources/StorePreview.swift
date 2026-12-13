#if DEBUG && targetEnvironment(simulator)
import Foundation

/// Drives the production SwiftUI views with isolated, fictional data. A normal
/// simulator launch has no scene, and device and Release builds omit this file.
@MainActor
enum StorePreview {
    enum Scene: String {
        case library, recording, transcript, export
    }

    static let scene: Scene? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "--audio2txt-store-preview"),
              let value = arguments.dropFirst(flag + 1).first else { return nil }
        return Scene(rawValue: value)
    }()

    // The preview initializer reads only this directory, before opening the
    // normal index, restoring an account or registering the audio recorder.
    static let root = URL.documentsDirectory.appending(path: "StorePreview", directoryHint: .isDirectory)

    static func recordings() throws -> [Recording] {
        let data = try Data(contentsOf: root.appending(path: "library.json"))
        return try JSONDecoder().decode([Recording].self, from: data)
    }

    // Render the same controls as during a take, without capturing the Mac's
    // microphone or creating a system Live Activity in the simulator.
    static var capture: Library.Capture {
        Library.Capture(id: UUID(), date: .now.addingTimeInterval(-138), editingText: false,
                        elapsed: 138, level: 0.91)
    }

    /// The script waits for this scene's own marker. A Release build, a failed
    /// fixture import or an empty index must never pass as a usable screenshot.
    static func run(library: Library) -> UUID? {
        guard let scene, library.error == nil, let first = library.visible.first,
              let file = library.audioURL(first), FileManager.default.fileExists(atPath: file.path),
              library.text(for: first) != nil else { return nil }
        do {
            try Data().write(to: root.appending(path: "\(scene.rawValue).ready"), options: .atomic)
            return first.id
        } catch {
            library.error = error.localizedDescription
            return nil
        }
    }
}
#endif
