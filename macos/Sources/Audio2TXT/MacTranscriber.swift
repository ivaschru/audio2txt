import AppKit
import WebKit

@MainActor
final class MacTranscriber: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    // Keep this temporary storage separate from the app's sign-in and Safari.
    // Each job gets its own loopback port and therefore its own OPFS origin.
    private static let scratchStore = WKWebsiteDataStore(
        forIdentifier: UUID(uuidString: "9F03BA41-D631-41F5-A4A8-940A43EF5296")!)
    private static var cleanUp: Task<Void, Never>?
    private static var jobs = 0
    private let speakers: Bool
    private let progress: (String, Int) -> Void
    private var view: WKWebView?
    private var pending: CheckedContinuation<Data, Error>?

    static func transcribe(_ file: URL, models: URL, resources: URL, speakers: Bool,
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
            return try await engine.load(page)
        } onCancel: {
            Task { @MainActor in engine.complete(.failure(CancellationError())) }
        }
    }

    private static func clearScratch() {
        // A stopped process cannot run JS cleanup. Remove its scratch before
        // the next request, without removing the WKWebsiteDataStore itself.
        cleanUp = Task {
            let types: Set<String> = [WKWebsiteDataTypeFileSystem, WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeCookies]
            await scratchStore.removeData(ofTypes: types, modifiedSince: .distantPast)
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
            do {
                guard let resources = Offline.portableEngine,
                      arguments.count == 2 || (arguments.count == 3 && arguments[2] == "--no-speakers") else {
                    throw AppError.message("Usage: --transcribe-local MODELS AUDIO [--no-speakers]")
                }
                let result = try await transcribe(URL(fileURLWithPath: arguments[1]),
                    models: URL(fileURLWithPath: arguments[0], isDirectory: true),
                    resources: resources, speakers: arguments.count == 2) { _, _ in }
                FileHandle.standardOutput.write(result)
                await cleanUp?.value
                exit(0)
            } catch {
                fputs(error.localizedDescription + "\n", stderr)
                exit(1)
            }
        }
        app.run()
        exit(1)
    }

    private func load(_ page: URL) async throws -> Data {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.scratchStore
        configuration.userContentController.add(self, name: "engine")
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
