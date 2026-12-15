import SwiftUI

// Один и тот же снимок приходит от установщика Mac и URLSession на iPhone.
// В знаменатель входят только файлы, которые ещё нужно скачать. Чтение
// последнего байта не означает успех, пока не проверена контрольная сумма.
struct ModelActivity: Equatable, Decodable, Sendable {
    let receivedBytes: Int64
    let totalBytes: Int64
    let verified: Bool
    let detail: String?

    init(receivedBytes: Int64 = 0, totalBytes: Int64 = 0, verified: Bool = false, detail: String? = nil) {
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.verified = verified
        self.detail = detail
    }

    var percent: Int {
        guard totalBytes > 0 else { return 0 }
        return verified ? 100 : min(99, Int(100 * receivedBytes / totalBytes))
    }

    var title: String {
        guard totalBytes > 0 else { return "Подготовка загрузки" }
        // Если остался только маленький словарь, не показываем «0 из 0 МБ».
        let (unit, label): (Int64, String) = totalBytes >= 1_000_000 ? (1_000_000, "МБ")
            : totalBytes >= 1_000 ? (1_000, "КБ") : (1, "Б")
        return "Загрузка моделей · \(percent)% · \(receivedBytes / unit) из \(totalBytes / unit) \(label)"
    }
}

struct ModelProgressView: View {
    let state: ModelActivity
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(state.title).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            if state.totalBytes > 0 {
                ProgressView(value: Double(state.percent), total: 100).accessibilityHidden(true)
            } else {
                ProgressView().controlSize(.small)
            }
            if let detail = state.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        // Отдельная кнопка остаётся доступна VoiceOver независимо от
        // обновления процентов. После проверки всех файлов останавливать нечего.
        if !state.verified {
            Button("Отменить загрузку", action: cancel)
                .buttonStyle(.bordered)
        }
    }
}
