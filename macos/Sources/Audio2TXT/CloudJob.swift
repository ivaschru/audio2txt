import Foundation

struct CloudJob: Decodable {
    let jobId: String
    let state: String
    let message: String
    let priceKopecks: Int?
    let shortageKopecks: Int?
    let queuePosition: Int?
    let finishSeconds: Double?
    let durationMs: Int?
    let progressPercent: Int?

    var progressMessage: String {
        // При наличии процента сервер уже собрал строку с этапом и доступной
        // оценкой для всех клиентов. Не повторяем время и не вычисляем долю
        // по таймеру. В очереди и при ответе старого сервера остаётся
        // отдельная оценка по finish_seconds.
        if state == "running", progressPercent != nil, !message.isEmpty { return message }
        var parts = [message.isEmpty ? "Расшифровываем в облаке…" : message]
        if state == "queued", let queuePosition { parts.append("место \(queuePosition)") }
        if let finishSeconds {
            let target = durationMs == nil ? "до проверки файла" : "до готовности"
            parts.append("\(target) \(Self.estimate(finishSeconds))")
        } else if state == "running" || state == "queued" {
            parts.append(state == "queued" ? "уточняем время ожидания" : "уточняем время обработки")
        }
        return parts.joined(separator: " · ")
    }

    // Такое же округление, как в личном кабинете. Даже при частом
    // обновлении статуса оценка не выглядит точным обратным отсчётом.
    private static func estimate(_ seconds: Double) -> String {
        if seconds < 5 { return "меньше 5 с" }
        if seconds <= 55 { return "около \(Int(ceil(seconds / 5)) * 5) с" }
        let minutes = Int(ceil(seconds / 60))
        let hours = minutes / 60
        let rest = minutes % 60
        if hours == 0 { return "около \(rest) мин" }
        return rest == 0 ? "около \(hours) ч" : "около \(hours) ч \(rest) мин"
    }
}
