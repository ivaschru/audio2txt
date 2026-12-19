import Foundation
import Observation

/// Статистика основного приложения. Расширение клавиатуры не линкует этот
/// файл, а режим клавиатуры через VoiceInput не вызывает record.
@MainActor @Observable
final class UsageStatistics {
    enum Event: String, CaseIterable {
        case active
        case transcriptOK = "transcript_ok", transcriptError = "transcript_error"
        case dictationOK = "dictation_ok", dictationError = "dictation_error"
    }

    static let shared = UsageStatistics(defaults: .standard)
    private let defaults: UserDefaults
    private let preference = "sendUsageStatistics"
    private let lastDay = "usageStatisticsLastDay"
    @ObservationIgnored private var session: URLSession?

    // Выбор действует только на этом устройстве, в том числе для гостя.
    // Смена аккаунта, синхронизация и обновления не отменяют отказ.
    var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: preference)
            if !enabled {
                session?.invalidateAndCancel()
                session = nil
            }
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        enabled = defaults.object(forKey: preference) as? Bool ?? true
    }

    /// Пропускаем повторные открытия за московский день. Отметку хранит
    /// только устройство. При потере ответа нет повтора, который мог бы дважды
    /// увеличить счётчик. Офлайн-события теряются, очереди на диске нет.
    func request(for event: Event, at now: Date) -> URLRequest? {
        guard enabled else { return nil }
        if event == .active {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
            let day = calendar.startOfDay(for: now)
            if let last = defaults.object(forKey: lastDay) as? Date, last >= day { return nil }
            defaults.set(day, forKey: lastDay)
        }
        // Вместо свободного текста или JSON передаём одно из пяти слов.
        // Время, данные записи, ошибки и идентификаторы здесь не нужны.
        #if os(macOS)
        let endpoint = "https://audio2txt.ru/api/v1/macos/usage"
        #else
        let endpoint = "https://audio2txt.ru/api/v1/ios/usage"
        #endif
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("Audio2TXT", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data(event.rawValue.utf8)
        return request
    }

    func record(_ event: Event) {
        // Прогоны симулятора и отладочные сборки не попадают в отчёт.
        #if !DEBUG && !targetEnvironment(simulator)
        guard let request = request(for: event, at: .now) else { return }
        if session == nil {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForResource = 10
            session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        }
        // Ни сеть, ни доступность отчёта не задерживают выдачу текста.
        session?.dataTask(with: request).resume()
        #endif
    }
}
