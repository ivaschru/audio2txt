import AppKit
import SwiftUI

enum AudioTheme: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "Как в системе"
        case .light: "Светлая"
        case .dark: "Тёмная"
        }
    }

    @MainActor var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum AudioTextScale: String, CaseIterable {
    case small, standard, large

    var title: String {
        switch self {
        case .small: "Мелкий"
        case .standard: "Стандартный"
        case .large: "Крупный"
        }
    }

    func size(_ points: CGFloat) -> CGFloat {
        switch self {
        case .small: (points * 0.9).rounded()
        case .standard: points
        case .large: (points * 1.2).rounded()
        }
    }
}

enum AudioRetention: Int, CaseIterable {
    case oneDay = 1, sevenDays = 7, thirtyDays = 30, oneYear = 365, never = 0

    var title: String {
        switch self {
        case .oneDay: "1 день"
        case .sevenDays: "7 дней"
        case .thirtyDays: "30 дней"
        case .oneYear: "365 дней"
        case .never: "Никогда не удалять"
        }
    }

    func hasElapsed(since saved: Date, now: Date) -> Bool {
        guard self != .never, let deadline = Calendar.current.date(byAdding: .day, value: rawValue, to: saved) else {
            return false
        }
        return deadline <= now
    }
}

enum AudioTextRole: Int {
    case caption = 11, callout = 13, body = 14, section = 16, heading = 17, title = 24, timer = 29
}

private struct AudioTextScaleKey: EnvironmentKey {
    static let defaultValue = AudioTextScale.standard
}

extension EnvironmentValues {
    var audioTextScale: AudioTextScale {
        get { self[AudioTextScaleKey.self] }
        set { self[AudioTextScaleKey.self] = newValue }
    }
}

private struct AudioFont: ViewModifier {
    @Environment(\.audioTextScale) private var scale
    let role: AudioTextRole
    let weight: Font.Weight
    let design: Font.Design
    let monospacedDigits: Bool

    func body(content: Content) -> some View {
        let font = Font.system(size: scale.size(CGFloat(role.rawValue)), weight: weight, design: design)
        content.font(monospacedDigits ? font.monospacedDigit() : font)
    }
}

extension View {
    func audioFont(_ role: AudioTextRole, weight: Font.Weight = .regular, design: Font.Design = .default,
                   monospacedDigits: Bool = false) -> some View {
        modifier(AudioFont(role: role, weight: weight, design: design, monospacedDigits: monospacedDigits))
    }
}
