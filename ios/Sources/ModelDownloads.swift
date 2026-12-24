import UIKit
import UserNotifications

/// iOS может поднять приложение только для выдачи результатов, без открытого
/// окна. Подключаем ту же сессию и отдаём системный completion после обработки
/// файлов, даже когда экраны настроек и записи уже уничтожены.
final class ModelSessionDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        ModelDownloads.shared.handleEvents(identifier, completion: completionHandler)
    }
}

@MainActor
final class ModelDownloads: NSObject, @preconcurrency URLSessionDownloadDelegate {
    static let shared: ModelDownloads = {
        let config = URLSessionConfiguration.background(withIdentifier: Bundle.main.bundleIdentifier! + ".models.v1")
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        return ModelDownloads(store: ModelStore(), configuration: config)
    }()

    private struct Plan: Codable {
        let id: UUID
        let includeSpeakers: Bool
        let hashes: Set<String>
        var mirrors: Set<String> = []
        // Старую фоновую загрузку восстанавливаем без добавления редактора.
        var includeEditor: Bool?
    }

    // Пока приложение приостановлено, сетью и повтором после временных
    // обрывов управляет iOS. Все диапазоны ставим в очередь сразу, пока
    // пользователь в приложении, чтобы не ждать пробуждения после каждого.
    private let configuration: URLSessionConfiguration
    private let store: ModelStore
    private lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)

    private init(store: ModelStore, configuration: URLSessionConfiguration) {
        self.store = store
        self.configuration = configuration
        super.init()
    }

    private var manifest: URL { store.root.appending(path: "download.json") }
    private var plan: Plan?
    private var total: Int64 = 0
    private var pending: [String: ModelTransfer.Part] = [:]
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var received: [String: Int64] = [:]
    private var checks: [String: Task<URL, Error>] = [:]
    private var waitingForSession = false
    private var notificationPending = false
    private var eventsDelivered = false
    private var backgroundCompletion: (() -> Void)?
    private var completion: ((Bool) -> Void)?
    var progress: ((ModelActivity?) -> Void)?
    var finished: ((Error?) -> Void)?

    func handleEvents(_ name: String, completion: @escaping () -> Void) {
        guard name == configuration.identifier else { completion(); return }
        backgroundCompletion = completion
        _ = session
        completeBackgroundEvents()
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        eventsDelivered = true
        completeBackgroundEvents()
    }

    private func completeBackgroundEvents() {
        guard let callback = backgroundCompletion, eventsDelivered, !waitingForSession,
              checks.isEmpty, !notificationPending else { return }
        backgroundCompletion = nil
        eventsDelivered = false
        callback()
    }

    // Вызов только при явном нажатии «Скачать». Отказ или задержка ответа
    // на системный запрос не блокируют загрузку и не мешают отмене.
    func start(includeSpeakers: Bool, includeEditor: Bool = false, completion: @escaping (Bool) -> Void) {
        guard plan == nil else { completion(false); return }
        self.completion = completion
        do {
            let files = try store.transfers(includeSpeakers: includeSpeakers, includeEditor: includeEditor).filter { !$0.installed }
            guard !files.isEmpty else { finish(success: true); return }
            var root = store.root
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
            let new = Plan(id: UUID(), includeSpeakers: includeSpeakers, hashes: Set(files.map(\.sha256)), includeEditor: includeEditor)
            try save(new)
            try prepare(files, for: new)
            enqueueMissing()
            Task {
                let center = UNUserNotificationCenter.current()
                if await center.notificationSettings().authorizationStatus == .notDetermined,
                   plan?.id == new.id, UIApplication.shared.applicationState == .active {
                    _ = try? await center.requestAuthorization(options: [.alert, .sound])
                }
            }
        } catch { finish(error: error) }
    }

    private func save(_ next: Plan) throws {
        try JSONEncoder().encode(next).write(to: manifest, options: .atomic)
        plan = next
    }

    func restore() {
        guard plan == nil, FileManager.default.fileExists(atPath: manifest.path) else { return }
        do {
            let saved = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: manifest))
            let files = try store.transfers(includeSpeakers: saved.includeSpeakers, includeEditor: saved.includeEditor == true)
            // После обновления устройства могли измениться сами веса. Берём
            // текущий набор вместе с уже готовой частью исходной загрузки.
            let selected = files.filter { saved.hashes.contains($0.sha256) || !$0.installed }
            let current = Plan(id: saved.id, includeSpeakers: saved.includeSpeakers,
                               hashes: Set(selected.map(\.sha256)), mirrors: saved.mirrors, includeEditor: saved.includeEditor)
            try save(current)
            waitingForSession = true
            try prepare(selected, for: current)
            // Сначала привязываем системные задачи. Они могли успеть отдать
            // файл ещё до возврата allTasks, поэтому сверяем живой список.
            Task {
                let running = await session.allTasks
                guard plan?.id == current.id else {
                    // Отмена могла произойти до того, как iOS перечислила
                    // задачи. Останавливаем только эту попытку, даже если
                    // пользователь уже нажал «Скачать» повторно.
                    for task in running where task.taskDescription?.hasPrefix("\(current.id).") == true {
                        task.cancel()
                    }
                    return
                }
                for task in running {
                    guard let download = task as? URLSessionDownloadTask, let key = matching(download) else {
                        task.cancel()
                        continue
                    }
                    tasks[key] = download
                    received[key] = download.countOfBytesReceived
                    if download.state == .suspended { download.resume() }
                }
                waitingForSession = false
                enqueueMissing()
                checkForCompletion()
                completeBackgroundEvents()
            }
        } catch { finish(error: error) }
    }

    private func prepare(_ files: [ModelTransfer], for plan: Plan) throws {
        total = files.reduce(0) { $0 + $1.size }
        for file in files where !file.installed {
            try prepareFile(file, mirrored: plan.mirrors.contains(file.sha256))
        }
        updateProgress()
    }

    private func prepareFile(_ file: ModelTransfer, mirrored: Bool) throws {
        let parts = file.parts(mirrored: mirrored)
        let manager = FileManager.default
        try manager.createDirectory(at: file.staging, withIntermediateDirectories: true)
        if file.sha256 == PhraseEditor.digest {
            // Отдельный каталог в App Group лежит вне обычного хранилища моделей.
            var folder = file.destination.deletingLastPathComponent()
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try folder.setResourceValues(flags)
        }
        // При завершении процесса посередине склейки остаётся временный
        // выход. Только атомарно перенесённые части считаем скачанными.
        // При сетевом сбое зеркала сохраняем готовые части основного
        // источника для следующего запуска. В подсчёт зеркала они не входят.
        let names = Set((parts + (mirrored ? file.parts(mirrored: false) : [])).map(\.name))
        for url in try manager.contentsOfDirectory(at: file.staging, includingPropertiesForKeys: nil)
            where !names.contains(url.lastPathComponent) {
            try manager.removeItem(at: url)
        }
        for part in parts where !manager.fileExists(atPath: part.path.path) {
            pending[part.key] = part
        }
        verifyIfComplete(file, mirrored: mirrored)
    }

    private func enqueueMissing() {
        guard let plan, !waitingForSession else { return }
        for (key, part) in pending where tasks[key] == nil {
            let task = session.downloadTask(with: part.request)
            task.taskDescription = "\(plan.id).\(key)"
            task.countOfBytesClientExpectsToReceive = part.count
            tasks[key] = task
            task.resume()
        }
        updateProgress()
    }

    // Одно имя диапазона может повториться после отмены. UUID загрузки и
    // номер задачи защищают новую попытку от запоздавших событий старой.
    private func matching(_ task: URLSessionDownloadTask) -> String? {
        guard let plan, let name = task.taskDescription else { return nil }
        let prefix = "\(plan.id)."
        guard name.hasPrefix(prefix) else { return nil }
        let key = String(name.dropFirst(prefix.count))
        guard pending[key] != nil else { return nil }
        if let current = tasks[key], current.taskIdentifier != task.taskIdentifier { return nil }
        return key
    }

    func refreshProgress() {
        guard plan != nil else { return }
        for (key, task) in tasks { received[key] = task.countOfBytesReceived }
        updateProgress()
    }

    private func updateProgress() {
        guard let plan else { return }
        // Считаем от исходного плана, включая проверенные файлы и части на
        // диске. Не складываем повторно байты неудачной попытки или зеркала.
        let remaining = pending.reduce(Int64(0)) { sum, item in
            let count = item.value.count
            return sum + count - min(count, max(0, received[item.key] ?? 0))
        }
        let detail = pending.isEmpty ? "Проверка моделей" :
            (pending.values.contains { plan.mirrors.contains($0.model.sha256) } ? "Повторная загрузка файла" : nil)
        progress?(ModelActivity(receivedBytes: total - remaining, totalBytes: total, detail: detail))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let key = matching(downloadTask) else { return }
        received[key] = totalBytesWritten
        updateProgress()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let key = matching(downloadTask), let part = pending[key] else { return }
        do {
            try part.accept(location, response: downloadTask.response)
            pending[key] = nil
            tasks[key] = nil
            received[key] = nil
            verifyIfComplete(part.model, mirrored: part.mirrored)
            updateProgress()
        } catch { failed(part.model, error: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let download = task as? URLSessionDownloadTask,
              let key = matching(download), let part = pending[key] else { return }
        // Пользовательская отмена уже сняла весь план. Отменённый системой
        // запрос или потерю соединения восстанавливаем с того же URL.
        // Фоновая URLSession сама ждёт доступной сети. Переключение на
        // зеркало в этом случае зря обнулило бы прогресс большого файла.
        if let code = (error as? URLError)?.code,
           code == .cancelled || code == .networkConnectionLost || code == .notConnectedToInternet {
            tasks[key] = nil
            received[key] = nil
            enqueueMissing()
        } else {
            failed(part.model, error: error)
        }
    }

    private func verifyIfComplete(_ file: ModelTransfer, mirrored: Bool) {
        let hash = file.sha256
        guard let id = plan?.id, !pending.values.contains(where: { $0.model.sha256 == hash }) else { return }
        let work = Task.detached(priority: .utility) { try file.assemble(mirrored: mirrored) }
        checks[hash] = work
        Task {
            let result = await work.result
            guard plan?.id == id else {
                if case .success(let url) = result { try? FileManager.default.removeItem(at: url) }
                return
            }
            checks[hash] = nil
            defer { completeBackgroundEvents() }
            do {
                try file.publish(result.get())
                checkForCompletion()
            } catch { failed(file, error: error) }
        }
    }

    private func failed(_ file: ModelTransfer, error: Error) {
        guard var next = plan else { return }
        // Ошибки локального диска повторным скачиванием не исправить.
        guard !next.mirrors.contains(file.sha256), !(error is CocoaError) else {
            finish(error: error)
            return
        }
        do {
            next.mirrors.insert(file.sha256)
            try save(next)
            for (key, part) in pending where part.model.sha256 == file.sha256 {
                pending[key] = nil
                received[key] = nil
                tasks.removeValue(forKey: key)?.cancel()
            }
            if error is ModelTransfer.ChecksumMismatch {
                // Контрольная сумма относится ко всему файлу. Индекс плохой
                // части неизвестен, поэтому на повторе ему нельзя доверять.
                try FileManager.default.removeItem(at: file.staging)
            }
            try prepareFile(file, mirrored: true)
            enqueueMissing()
        } catch { finish(error: error) }
    }

    private func checkForCompletion() {
        guard let plan, pending.isEmpty, checks.isEmpty, !waitingForSession else { return }
        guard store.hasRecognition, !plan.includeSpeakers || store.hasSpeakers,
              plan.includeEditor != true || store.hasEditor else {
            finish(error: AppError.message("Не все модели установлены. Повторите загрузку."))
            return
        }
        progress?(ModelActivity(receivedBytes: total, totalBytes: total, verified: true))
        if UIApplication.shared.applicationState == .background {
            notificationPending = true
            Task {
                defer {
                    notificationPending = false
                    completeBackgroundEvents()
                }
                let center = UNUserNotificationCenter.current()
                let settings = await center.notificationSettings()
                guard settings.authorizationStatus == .authorized,
                      UIApplication.shared.applicationState == .background else { return }
                let content = UNMutableNotificationContent()
                content.title = "Модели скачаны"
                content.body = "Audio2TXT готов к работе."
                content.sound = .default
                let request = UNNotificationRequest(identifier: "models.\(plan.id)", content: content, trigger: nil)
                try? await center.add(request)
            }
        }
        finish(success: true)
    }

    func cancel() {
        guard plan != nil else { return }
        finish()
    }

    private func finish(success: Bool = false, error: Error? = nil) {
        // Снимаем намерение до cancel(), иначе iOS может восстановить его
        // на следующем запуске. Проверенные файлы остаются доступными.
        plan = nil
        try? FileManager.default.removeItem(at: manifest)
        for task in tasks.values { task.cancel() }
        for work in checks.values { work.cancel() }
        tasks.removeAll()
        pending.removeAll()
        received.removeAll()
        checks.removeAll()
        waitingForSession = false
        progress?(nil)
        finished?(error)
        let done = completion
        completion = nil
        done?(success)
        completeBackgroundEvents()
    }
}

#if DEBUG && targetEnvironment(simulator)
// Реальные URLSessionTask, но ни один тестовый запрос не выходит в сеть.
// До явной отмены держим их незавершёнными, как при долгом ожидании сети.
private final class WaitingModelProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

extension ModelDownloads {
    static func checkRecovery() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let store = ModelStore(root: root)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaitingModelProtocol.self]
        let test = ModelDownloads(store: store, configuration: config)
        defer { test.session.invalidateAndCancel() }
        let files = try store.transfers(includeSpeakers: false)
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        var activity: ModelActivity?
        var results = [Bool]()
        test.progress = { activity = $0 }
        test.start(includeSpeakers: false) { results.append($0) }
        precondition(activity?.totalBytes == total && !test.tasks.isEmpty)
        let snapshot = try Data(contentsOf: test.manifest)
        let stale = test.tasks.values.first!
        test.cancel()
        precondition(results == [false] && activity == nil && !manager.fileExists(atPath: test.manifest.path))
        test.restore()
        precondition(test.plan == nil)

        // После перезапуска уже сохранён один диапазон, а в URLSession
        // больше нет задач этой загрузки. Запросить нужно только остальные.
        let first = files[0].parts(mirrored: false)[0]
        try Data(count: Int(first.count)).write(to: first.path)
        try snapshot.write(to: test.manifest)
        test.restore()
        precondition(activity?.receivedBytes == first.count && activity?.totalBytes == total)
        precondition(test.pending[first.key] == nil)
        test.cancel()
        test.start(includeSpeakers: false) { results.append($0) }
        // Событие старой загрузки после немедленного повтора не должно
        // влиять на прогресс и запускать резервный источник.
        test.urlSession(test.session, task: stale, didCompleteWithError: URLError(.badServerResponse))
        precondition(test.plan?.mirrors.isEmpty == true && test.tasks[first.key] == nil)
        precondition(activity?.receivedBytes == first.count)

        // При обрыве повторяется тот же диапазон, исключая байты прерванной
        // попытки. У стойкой ошибки HTTP другой путь – одна задача на зеркало.
        let next = files[0].parts(mirrored: false)[1]
        let interrupted = test.tasks[next.key]!
        test.urlSession(test.session, downloadTask: interrupted, didWriteData: 20,
                        totalBytesWritten: 20, totalBytesExpectedToWrite: next.count)
        precondition(activity?.receivedBytes == first.count + 20)
        test.urlSession(test.session, task: interrupted, didCompleteWithError: URLError(.networkConnectionLost))
        interrupted.cancel()
        let retried = test.tasks[next.key]!
        precondition(retried !== interrupted && activity?.receivedBytes == first.count)
        precondition(retried.originalRequest?.value(forHTTPHeaderField: "Range") ==
                     next.request.value(forHTTPHeaderField: "Range"))
        test.urlSession(test.session, task: retried, didCompleteWithError: URLError(.badServerResponse))
        let mirror = files[0].parts(mirrored: true)[0]
        precondition(test.tasks[mirror.key]?.originalRequest?.url == files[0].mirror)
        precondition(test.tasks[next.key] == nil && manager.fileExists(atPath: first.path.path))
        test.cancel()
        await Task.yield()
        precondition(results == [false, false] && activity == nil && !store.hasRecognition)

        // Временный каталог имитирует уже проверенные файлы старой версии.
        // Веса не открываем и никуда не отправляем. Важно, чтобы очередь
        // зависела от конкретного недостающего файла, а не от всей группы.
        let all = try store.transfers(includeSpeakers: true)
        func markInstalled(_ file: ModelTransfer) throws {
            try manager.createDirectory(at: file.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file.destination)
            try file.sha256.write(to: file.destination.appendingPathExtension("sha256"), atomically: true, encoding: .utf8)
        }
        try files.forEach(markInstalled)
        precondition(store.hasRecognition && store.missingSpeakerModels == ["Nemotron", "ConvTasNet"])
        let separator = all.first { $0.destination.lastPathComponent == "convtasnet_16k.onnx" }!
        for file in all where !file.installed && file.sha256 != separator.sha256 { try markInstalled(file) }
        precondition(store.missingSpeakerModels == ["ConvTasNet"])
        test.start(includeSpeakers: true) { results.append($0) }
        precondition(test.plan?.hashes == Set([separator.sha256]))
        test.cancel()
        try markInstalled(separator)
        precondition(store.hasSpeakers)
        let configFile = all.first { $0.destination.lastPathComponent == "config.json" }!
        try manager.removeItem(at: configFile.destination.appendingPathExtension("sha256"))
        precondition(store.missingSpeakerModels == ["Nemotron"] && !store.hasSpeakers)
        test.start(includeSpeakers: true) { results.append($0) }
        precondition(test.plan?.hashes == Set([configFile.sha256]))
        test.cancel()
        precondition(store.hasRecognition && separator.installed)
        // Обновление поверх готового GigaAM загружает только редактор.
        // Незавершённая разметка говорящих не входит в эту попытку.
        let dictation = try store.transfers(includeSpeakers: false, includeEditor: true)
        let editor = dictation.first { $0.sha256 == PhraseEditor.digest }!
        test.start(includeSpeakers: false, includeEditor: true) { results.append($0) }
        precondition(test.plan?.hashes == Set([editor.sha256]) && activity?.totalBytes == editor.size)
        test.cancel()
        precondition(store.hasRecognition && !store.hasEditor)
        try markInstalled(editor)
        precondition(store.hasEditor && dictation.allSatisfy(\.installed))
    }
}
#endif
