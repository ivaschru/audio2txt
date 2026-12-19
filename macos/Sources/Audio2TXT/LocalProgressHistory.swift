import Foundation

// У каждого этапа свои последние 32 замера в секундах на секунду аудио.
// Например, длинная серия монологов не вытеснит замеры разделения голосов.
// Эти данные относятся к скорости компьютера, в документ и синхронизацию
// они не попадают. Разметка меняет нагрузку и на распознавание речи.
@MainActor
struct LocalProgressHistory {
    let speakers: Bool
    var defaults: UserDefaults = .standard

    private var key: String {
        #if arch(arm64)
        let cpu = "arm64"
        #else
        let cpu = "x86_64"
        #endif
        return "localProgress.v1.\(cpu).\(speakers ? "speakers" : "speech")"
    }

    var samples: [String: [Double]] {
        defaults.dictionary(forKey: key) as? [String: [Double]] ?? [:]
    }

    func append(_ sample: [String: Double]) {
        // Пока шла расшифровка, могла завершиться другая. Читаем свежие
        // значения и записываем их без пауз на основном потоке.
        var updated = samples
        for (stage, rate) in sample {
            updated[stage] = Array(((updated[stage] ?? []) + [rate]).suffix(32))
        }
        defaults.set(updated, forKey: key)
    }
}
