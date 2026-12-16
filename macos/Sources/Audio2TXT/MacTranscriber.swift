#if canImport(Audio2TXTInference)
import Audio2TXTInference
#endif
import AppKit
import Darwin
import WebKit

@MainActor
final class MacTranscriber: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    // Разные порты изолируют входные файлы в WebKit, но removeData
    // очищает сразу все порты одного хранилища. Поэтому параллельным
    // процессам приложения и --transcribe-local нужны разные хранилища.
    // Внутри процесса экземпляр общий, порядок очистки задаёт jobs.
    private static let scratch = reserveScratch()

    private static func reserveScratch() -> (store: WKWebsiteDataStore, lease: FileHandle?) {
        let files = FileManager.default
        let folder = URL.applicationSupportDirectory
            .appending(path: "Audio2TXT/TranscriptionStores", directoryHint: .isDirectory)
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        let names = (try? files.contentsOfDirectory(atPath: folder.path)) ?? []
        // Старые сборки без блокировок могут работать одновременно с
        // новой и очистить старое хранилище в любой момент. Исключаем его
        // из пула, в том числе при обновлении с промежуточной сборки.
        // Остальные UUID возвращаются в пул и при аварийном завершении.
        let original = UUID(uuidString: "9F03BA41-D631-41F5-A4A8-940A43EF5296")!
        let known = names.compactMap { UUID(uuidString: $0) }.filter { $0 != original }
        for id in known + [UUID()] {
            let path = folder.appendingPathComponent(id.uuidString).path
            // macOS атомарно захватывает свободный файл при открытии.
            // Занятый пропускаем без ожидания. Дескриптор остаётся жив
            // до выхода процесса и не наследуется дочерними программами.
            let fd = open(path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
            if fd >= 0 {
                return (WKWebsiteDataStore(forIdentifier: id),
                        FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            }
        }
        // Временный сбой записи каталога не должен мешать распознаванию.
        // В этом случае новый UUID никем не занят и очищается как обычно.
        return (WKWebsiteDataStore(forIdentifier: UUID()), nil)
    }
    private static var cleanUp: Task<Void, Never>?
    private static var jobs = 0
    private let speakers: Bool
    private let progress: (String, Int) -> Void
    private var view: WKWebView?
    private var pending: CheckedContinuation<Data, Error>?

    static func transcribe(_ file: URL, models: URL, resources: URL, speakers: Bool, hotwords: String = "",
                           progress: @escaping (String, Int) -> Void) async throws -> Data {
        // Clear crash leftovers on first use, and never delete another
        // transcription's origin while it is still reading or writing files.
        if cleanUp == nil { clearScratch() }
        jobs += 1
        defer {
            jobs -= 1
            if jobs == 0 { clearScratch() }
        }
        await cleanUp?.value
        try Task.checkCancellation()
        let server = try EngineLocalServer(resources: resources, models: models, audio: file)
        defer { server.stop() }
        let page = try await server.start()
        let engine = MacTranscriber(speakers: speakers, progress: progress)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await engine.load(page, models: models, hotwords: hotwords)
        } onCancel: {
            Task { @MainActor in engine.complete(.failure(CancellationError())) }
        }
    }

    private static func clearScratch() {
        // A stopped process cannot run JS cleanup. Remove its scratch before
        // the next request, without removing the WKWebsiteDataStore itself.
        cleanUp = Task {
            let types: Set<String> = [WKWebsiteDataTypeFileSystem, WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeCookies]
            await scratch.store.removeData(ofTypes: types, modifiedSince: .distantPast)
        }
    }

    private init(speakers: Bool, progress: @escaping (String, Int) -> Void) {
        self.speakers = speakers
        self.progress = progress
    }

    // The CLI is used by offline.py and release checks. It shares the
    // production recognizer, but creates no library, account or menu item.
    static func runCommand(_ arguments: [String]) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task {
            let status: Int32
            do {
                guard let resources = Offline.portableEngine,
                      arguments.count == 2 || (arguments.count == 3 && arguments[2] == "--no-speakers") else {
                    throw AppError.message("Usage: --transcribe-local MODELS AUDIO [--no-speakers]")
                }
                let result = try await transcribe(URL(fileURLWithPath: arguments[1]),
                    models: URL(fileURLWithPath: arguments[0], isDirectory: true),
                    resources: resources, speakers: arguments.count == 2) { _, _ in }
                FileHandle.standardOutput.write(result)
                status = 0
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                status = 1
            }
            await cleanUp?.value
            // A failed worker can reject the WebKit job while the sibling
            // queue is still resolving an ONNX graph. Stop both threads before
            // the C++ exit handlers can tear down ONNX Runtime's global tables.
            Darwin._exit(status)
        }
        app.run()
        Darwin._exit(1)
    }

    private func load(_ page: URL, models: URL, hotwords: String) async throws -> Data {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.scratch.store
        configuration.userContentController.add(self, name: "engine")
        #if canImport(Audio2TXTInference)
        // A release bundle ships the native Apple graphs. Developer builds
        // without those graphs keep using the portable workers.
        if Audio2TXTUsesSharedEncoder() {
            Audio2TXTInstallInference(configuration.userContentController, models, page, hotwords)
        }
        #endif
        // This worker has no visible page. It must finish while the user
        // keeps the library closed or uses another app in a different Space.
        configuration.preferences.inactiveSchedulingPolicy = .none
        let browser = WKWebView(frame: .zero, configuration: configuration)
        view = browser
        browser.navigationDelegate = self
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            browser.load(URLRequest(url: page))
        }
    }

    private func complete(_ result: Result<Data, Error>) {
        guard let pending else { return }
        self.pending = nil
        view?.stopLoading()
        view?.configuration.userContentController.removeScriptMessageHandler(forName: "engine")
        view = nil
        pending.resume(with: result)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            view?.evaluateJavaScript("window.runAudio2TXT(\(speakers ? "true" : "false")); undefined") { [weak self] _, error in
                if let error { self?.complete(.failure(error)) }
            }
        case "progress":
            if let label = body["label"] as? String, let percent = body["percent"] as? Int {
                progress(label, percent)
            }
        case "result":
            do {
                let data = try JSONSerialization.data(withJSONObject: body["document"] ?? [:])
                complete(.success(data))
            } catch {
                complete(.failure(error))
            }
        case "error":
            complete(.failure(AppError.message(body["message"] as? String ?? "Сбой локальной расшифровки.")))
        default: break
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        complete(.failure(error))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        complete(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        complete(.failure(AppError.message("macOS остановила локальный движок. Попробуйте расшифровать запись ещё раз.")))
    }
}
