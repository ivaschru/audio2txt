#if A2_IOS_NATIVE || canImport(Audio2TXTInference)
import Audio2TXTInference
#endif
import UIKit
import WebKit

@MainActor
final class LocalEngine: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    // Keep this temporary storage separate from the app's sign-in and Safari.
    // Each job gets its own loopback port and therefore its own OPFS origin.
    private static let scratchStore = WKWebsiteDataStore(
        forIdentifier: UUID(uuidString: "4B8AA59D-FD9D-41EF-B68F-BC4F15C6BEA4")!)
    private static var cleanUp: Task<Void, Never>?
    private static var jobs = 0
    private let speakers: Bool
    private let dictation: Bool
    private let caseHints: String
    private let inFlight = DispatchGroup()
    private let history: LocalProgressHistory?
    private let duration: TimeInterval?
    private let progress: (String, Int) -> Void
    private var view: WKWebView?
    private var pending: CheckedContinuation<Transcript, Error>?

    static func transcribe(_ file: URL, models: ModelStore, speakers: Bool, dictation: Bool = false,
                           dictionary: TranscriptionDictionary = .empty, duration: TimeInterval? = nil,
                           progress: @escaping (String, Int) -> Void) async throws -> Transcript {
        guard let resources = Bundle.main.resourceURL?.appending(path: "PortableEngine"),
              FileManager.default.fileExists(atPath: resources.appending(path: "index.html").path) else {
            throw AppError.message("В сборке отсутствует общий движок Audio2TXT.")
        }
        jobs += 1
        defer {
            jobs -= 1
            if jobs == 0 { clearScratch() }
        }
        await cleanUp?.value
        try Task.checkCancellation()
        let server = try EngineLocalServer(resources: resources, audio: file) { models.asset($0) }
        defer { server.stop() }
        let page = try await server.start()
        let engine = LocalEngine(speakers: speakers, dictation: dictation, caseHints: dictation ? dictionary.hints : "",
                                 duration: duration, progress: progress)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            // Apply exact rules once, after speaker assignment and before
            // the document is saved, exported or synchronized.
            let text = try await engine.load(page, models: models.root, hotwords: dictionary.hotwords)
            return dictionary.apply(to: text, distinguishSpeakers: speakers)
        } onCancel: {
            Task { @MainActor in engine.complete(.failure(CancellationError())) }
        }
    }

    static func clearScratch() {
        // A stopped process cannot run JS cleanup. Remove its scratch before
        // the next request, without removing the WKWebsiteDataStore itself.
        cleanUp = Task {
            let types: Set<String> = [WKWebsiteDataTypeFileSystem, WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeCookies]
            await scratchStore.removeData(ofTypes: types, modifiedSince: .distantPast)
        }
    }

    private init(speakers: Bool, dictation: Bool, caseHints: String, duration: TimeInterval?, progress: @escaping (String, Int) -> Void) {
        self.speakers = speakers
        self.dictation = dictation
        self.caseHints = caseHints
        self.progress = progress
        self.duration = duration
        // Профиль пополняют только обычные записи библиотеки. Диктовка
        // и диагностические вызовы движка не меняют оценки времени.
        self.history = dictation || duration == nil ? nil : LocalProgressHistory(speakers: speakers)
    }

    private func load(_ page: URL, models: URL, hotwords: String) async throws -> Transcript {
        let configuration = WKWebViewConfiguration()
        // Во время локального задания WebKit обрабатывает сообщения даже
        // если окно уже потеряло фокус или ещё не получило keyWindow.
        // Как на Mac, не приостанавливаем отделённую страницу вычислений.
        // Фоновое время по-прежнему выделяет iOS. Отмена закрывает страницу.
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.websiteDataStore = Self.scratchStore
        configuration.userContentController.add(self, name: "engine")
        #if A2_IOS_NATIVE
        // В Debug и Release используем один путь. Обязательный импорт выше
        // выявляет отсутствие библиотеки уже при сборке приложения.
        Audio2TXTInstallInferenceForJob(configuration.userContentController, models, page, dictation, hotwords, inFlight)
        #elseif canImport(Audio2TXTInference)
        // В тестовой сборке с новым графом пользователь получает тот же
        // движок, что и в автоматической проверке. В ранних прототипах
        // оставляем явный выбор, чтобы повторять предыдущие измерения.
        if Audio2TXTUsesSharedEncoder() || ProcessInfo.processInfo.arguments.contains("--audio2txt-native-smoke") {
            Audio2TXTInstallInferenceForJob(configuration.userContentController, models, page, dictation, hotwords, inFlight)
        }
        #endif
        let browser = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        view = browser
        browser.navigationDelegate = self
        // A detached WKWebView is suspended by iOS even with an active
        // foreground app. Keep its rendering surface behind the app's UI.
        browser.isUserInteractionEnabled = false
        browser.accessibilityElementsHidden = true
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.insertSubview(browser, at: 0)
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            browser.load(URLRequest(url: page))
        }
    }

    private func complete(_ result: Result<Transcript, Error>) {
        guard let pending else { return }
        self.pending = nil
        view?.stopLoading()
        // Отключаем оба канала до ожидания уже отправленных блоков.
        // Иначе отменённая страница успеет запустить следующий проход.
        view?.configuration.userContentController.removeAllScriptMessageHandlers()
        view?.removeFromSuperview()
        view = nil
        inFlight.notify(queue: .main) { pending.resume(with: result) }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard pending != nil, message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            #if A2_IOS_NATIVE
            let requireNative = true
            #else
            let requireNative = false
            #endif
            // Время передаём отдельными аргументами WebKit. Оно не входит
            // в расшифровку и не отправляется вместе с ней при синхронизации.
            view?.callAsyncJavaScript("window.runAudio2TXT(speakers, dictation, requireNative, history, duration, caseHints);",
                arguments: ["speakers": speakers, "dictation": dictation, "requireNative": requireNative,
                            "history": history?.samples ?? [:], "duration": duration ?? 0, "caseHints": caseHints],
                in: nil, in: .page) { [weak self] result in
                if case .failure(let error) = result { self?.complete(.failure(error)) }
            }
        case "progress":
            if let label = body["label"] as? String, let percent = body["percent"] as? Int {
                progress(label, percent)
            }
        case "result":
            do {
                let data = try JSONSerialization.data(withJSONObject: body["document"] ?? [:])
                let document = try JSONDecoder().decode(Transcript.self, from: data)
                if let timing = body["timing"] as? [String: Double] { history?.append(timing) }
                complete(.success(document))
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
        complete(.failure(AppError.message("iOS остановила локальный движок. Попробуйте расшифровать запись ещё раз.")))
    }
}
