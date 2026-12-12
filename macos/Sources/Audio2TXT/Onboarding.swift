import Combine
import Foundation
import SwiftUI

@MainActor
final class Onboarding: ObservableObject {
    enum Step: Int, CaseIterable {
        case intro, add, transcribe, export, dictation

        var title: String {
            switch self {
            case .intro: "Быстрый старт"
            case .add: "Добавь аудио"
            case .transcribe: "Выбери, где расшифровать"
            case .export: "Забери текст"
            case .dictation: "Назначь клавишу диктовки"
            }
        }

        var detail: String {
            switch self {
            case .intro:
                "За четыре подсказки покажем, где добавить аудио, расшифровать запись, экспортировать текст и настроить диктовку."
            case .add:
                "Плюс рядом с «Записи» открывает импорт файла и запись микрофона или звука Mac."
            case .transcribe:
                "Открой запись и выбери, где расшифровать аудио."
            case .export:
                "Меню «Экспорт» появится у готовой расшифровки."
            case .dictation:
                "Открой настройки шестерёнкой. В разделе «Диктовка» включи функцию и назначь сочетание. При первом использовании macOS может попросить доступ."
            }
        }

        fileprivate var target: OnboardingTarget? {
            switch self {
            case .intro: nil
            case .add: .add
            case .transcribe: .transcribe
            case .export: .export
            case .dictation: .settings
            }
        }
    }

    @Published private(set) var step: Step?
    @Published private(set) var showsQuickStart: Bool
    private let defaults: UserDefaults
    private var onDismiss: (() -> Void)?
    private static let offeredKey = "hasOfferedQuickStart"
    private static let hiddenKey = "quickStartHiddenInLibrary"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsQuickStart = !defaults.bool(forKey: Self.hiddenKey)
    }

    func offerOnFirstVisit() {
        guard showsQuickStart, !defaults.bool(forKey: Self.offeredKey) else { return }
        open()
    }

    func open(onDismiss: (() -> Void)? = nil) {
        // Remember the offer when it is shown. Closing the window or quitting
        // mid-tour should not make a first-visit prompt reappear at each launch.
        defaults.set(true, forKey: Self.offeredKey)
        self.onDismiss = onDismiss
        step = .intro
    }

    func dismiss() {
        step = nil
        let after = onDismiss
        onDismiss = nil
        after?()
    }

    func next() {
        guard let step else { return }
        if let following = Step(rawValue: step.rawValue + 1) {
            self.step = following
        } else {
            dismiss()
        }
    }

    func back() {
        guard let step, let previous = Step(rawValue: step.rawValue - 1) else { return }
        self.step = previous
    }

    func hideQuickStart() {
        // Sidebar visibility is independent of the tour. Settings can reopen
        // the tour without restoring the library entry the user dismissed.
        defaults.set(true, forKey: Self.hiddenKey)
        showsQuickStart = false
        if onDismiss == nil { dismiss() }
    }

    fileprivate var canHideFromTour: Bool { showsQuickStart && onDismiss == nil }
}

struct OnboardingQuickStart: View {
    @ObservedObject var onboarding: Onboarding

    var body: some View {
        if onboarding.showsQuickStart {
            HStack(spacing: 4) {
                Button {
                    onboarding.open()
                } label: {
                    Label("Быстрый старт", systemImage: "questionmark.circle")
                }
                .buttonStyle(ActionButtonStyle(.quiet))
                Spacer(minLength: 0)
                OnboardingHideButton(onboarding: onboarding)
                    .onboardingTarget(.hideQuickStart)
            }
        }
    }
}

private struct OnboardingHideButton: View {
    let onboarding: Onboarding

    var body: some View {
        Button(action: onboarding.hideQuickStart) {
            Image(systemName: "xmark").audioFont(.caption, weight: .semibold)
        }
        .buttonStyle(ActionButtonStyle(.quiet))
        .help("Скрыть «Быстрый старт» из библиотеки")
        .accessibilityLabel("Скрыть «Быстрый старт» из библиотеки")
    }
}

enum OnboardingTarget: Hashable {
    case add, transcribe, export, settings, hideQuickStart
}

private struct OnboardingAnchors: PreferenceKey {
    static let defaultValue: [OnboardingTarget: Anchor<CGRect>] = [:]

    static func reduce(value: inout [OnboardingTarget: Anchor<CGRect>],
                       nextValue: () -> [OnboardingTarget: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, current in current }
    }
}

extension View {
    func onboardingTarget(_ target: OnboardingTarget) -> some View {
        anchorPreference(key: OnboardingAnchors.self, value: .bounds) { [target: $0] }
    }

    func onboardingTour(_ onboarding: Onboarding) -> some View {
        modifier(OnboardingTour(onboarding: onboarding))
    }
}

private struct OnboardingTour: ViewModifier {
    @ObservedObject var onboarding: Onboarding

    func body(content: Content) -> some View {
        content
            // Real actions are unavailable through the mouse or keyboard
            // while demonstrating the same controls. Put the overlay after
            // these modifiers so the coach still receives input.
            .disabled(onboarding.step != nil)
            .allowsHitTesting(onboarding.step == nil)
            .accessibilityHidden(onboarding.step != nil)
            .overlayPreferenceValue(OnboardingAnchors.self) { anchors in
                if let step = onboarding.step {
                    GeometryReader { geometry in
                        let target = step.target.flatMap { anchors[$0] }.map { geometry[$0] }
                        ZStack(alignment: .bottomTrailing) {
                            spotlight(size: geometry.size, target: target)
                            if onboarding.canHideFromTour, let closeAnchor = anchors[.hideQuickStart] {
                                // Let the user opt out directly from the sidebar
                                // without unblocking any real library actions.
                                let close = geometry[closeAnchor]
                                OnboardingHideButton(onboarding: onboarding)
                                    .frame(width: close.width, height: close.height)
                                    .background(panel, in: RoundedRectangle(cornerRadius: 8))
                                    .position(x: close.midX, y: close.midY)
                            }
                            OnboardingCoach(onboarding: onboarding, step: step)
                                .frame(width: max(0, min(504, geometry.size.width - 48)))
                                .padding(24)
                        }
                    }
                }
            }
    }

    private func spotlight(size: CGSize, target: CGRect?) -> some View {
        // Resolve anchors on every layout so window resizing and the native
        // split-view divider move the highlight with the real control.
        let cutout = target?.insetBy(dx: -4, dy: -4)
        let radius = CGSize(width: 9, height: 9)
        return Path { path in
            path.addRect(CGRect(origin: .zero, size: size))
            if let cutout { path.addRoundedRect(in: cutout, cornerSize: radius) }
        }
        .fill(.black.opacity(0.16), style: FillStyle(eoFill: true))
        .overlay {
            if let cutout {
                RoundedRectangle(cornerRadius: radius.width)
                    .strokeBorder(accent, lineWidth: 2)
                    .frame(width: cutout.width, height: cutout.height)
                    .position(x: cutout.midX, y: cutout.midY)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct OnboardingCoach: View {
    let onboarding: Onboarding
    let step: Onboarding.Step
    @FocusState private var nextFocused: Bool
    @AccessibilityFocusState private var titleFocused: Bool
    private let outline = RoundedRectangle(cornerRadius: 12)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(step == .intro ? "Знакомство с приложением" : "Шаг \(step.rawValue) из \(Onboarding.Step.allCases.count - 1)")
                    .audioFont(.caption)
                    .foregroundStyle(secondary)
                Spacer()
                if step != .intro {
                    Button(action: onboarding.dismiss) { Image(systemName: "xmark") }
                        .buttonStyle(ActionButtonStyle(.icon))
                        .keyboardShortcut(.cancelAction)
                        .help("Закрыть подсказки")
                        .accessibilityLabel("Закрыть подсказки")
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(step.title)
                    .audioFont(.title, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                Text(step.detail)
                    .audioFont(.callout)
                    .foregroundStyle(secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if step != .intro {
                OnboardingExample(step: step)
                    .id(step)
            }
            HStack(spacing: 8) {
                Spacer()
                if step == .intro {
                    Button("Пропустить", action: onboarding.dismiss)
                        .buttonStyle(ActionButtonStyle(.quiet))
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("Назад", action: onboarding.back)
                        .buttonStyle(ActionButtonStyle(.secondary))
                }
                Button(step == .dictation ? "Готово" : "Далее", action: onboarding.next)
                    .buttonStyle(ActionButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .focused($nextFocused)
            }
        }
        .padding(18)
        .background(paper, in: outline)
        .overlay { outline.strokeBorder(stroke, lineWidth: 1).allowsHitTesting(false) }
        .overlay(alignment: .leading) {
            Capsule().fill(accent).frame(width: 3).padding(.vertical, 11).allowsHitTesting(false)
        }
        .foregroundStyle(ink)
        .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
        .onAppear { nextFocused = true }
        .task(id: step) { titleFocused = true }
    }
}

private struct OnboardingExample: View {
    let step: Onboarding.Step
    @State private var cloud = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Пример").audioFont(.caption).foregroundStyle(secondary)
            switch step {
            case .intro:
                EmptyView()
            case .add:
                option("Добавить из файла", icon: "doc.badge.plus")
                option("Начать запись на Mac", icon: "record.circle")
            case .transcribe:
                HStack(spacing: 7) {
                    mode("На Mac", icon: "laptopcomputer", isCloud: false)
                    mode("В облаке", icon: "cloud", isCloud: true)
                }
                Text(cloud ? "Обработка на сервере начинается после запуска расшифровки."
                           : "После загрузки модели аудио обрабатывается на Mac.")
                    .audioFont(.caption)
                    .foregroundStyle(secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .export:
                option("Копировать в буфер обмена", icon: "doc.on.doc")
                option("Копировать путь к TXT-файлу", icon: "doc.text")
                option("Сохранить в файл", icon: "square.and.arrow.down")
            case .dictation:
                HStack(spacing: 8) {
                    option("Диктовка", icon: "mic")
                    Image(systemName: "chevron.right").audioFont(.caption).accessibilityHidden(true)
                    option("Горячая клавиша", icon: "keyboard")
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(panel, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Пример")
    }

    private func mode(_ title: String, icon: String, isCloud: Bool) -> some View {
        // This picker only changes the description in the sample. It has no
        // connection to the library, models or Audio2TXT cabinet.
        Button { cloud = isCloud } label: {
            option(title, icon: icon)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
        }
        .buttonStyle(ActionButtonStyle(.row(selected: cloud == isCloud)))
        .accessibilityAddTraits(cloud == isCloud ? .isSelected : [])
    }

    private func option(_ title: String, icon: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: icon).foregroundStyle(accent).accessibilityHidden(true)
        }
        .audioFont(.callout, weight: .medium)
    }
}
