import BackgroundTasks
import Foundation

@available(iOS 26.0, *)
@MainActor
final class BackgroundTranscription {
    static let shared = BackgroundTranscription()
    private let prefix = Bundle.main.bundleIdentifier! + ".transcript"
    private var launches: [String: (BGContinuedProcessingTask) -> Void] = [:]

    func run(_ work: @escaping @MainActor (BGContinuedProcessingTask?) async -> Bool) async {
        let identifier = prefix + "." + UUID().uuidString
        let scheduler = BGTaskScheduler.shared
        // The wildcard in Info.plist permits the namespace. Continued tasks
        // register the concrete identifier immediately before submission.
        let registered = scheduler.register(forTaskWithIdentifier: identifier, using: .main) { task in
            // The scheduler invokes this handler on the main queue. A launch
            // without a matching request has no live recording to process.
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask,
                      let launch = self.launches.removeValue(forKey: task.identifier) else {
                    task.setTaskCompleted(success: false)
                    return
                }
                launch(task)
            }
        }
        guard registered else {
            _ = await work(nil)
            return
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            launches[identifier] = { task in
                task.progress.totalUnitCount = 100
                let processing = Task { @MainActor in
                    let success = await work(task)
                    if success { task.progress.completedUnitCount = 100 }
                    task.setTaskCompleted(success: success)
                    done.resume()
                }
                // Cancellation stops the inference before any new result is
                // written. The old transcript/audio remain in the library.
                task.expirationHandler = { processing.cancel() }
            }
            let request = BGContinuedProcessingTaskRequest(
                identifier: identifier, title: "Расшифровка Audio2TXT", subtitle: "Подготовка аудио")
            request.strategy = .fail
            do {
                try scheduler.submit(request)
            } catch {
                launches.removeValue(forKey: identifier)
                // When the system cannot give the job a slot, continue in the
                // foreground using the same offline path.
                Task { @MainActor in
                    _ = await work(nil)
                    done.resume()
                }
            }
        }
    }
}
