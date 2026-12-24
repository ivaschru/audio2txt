import AppKit
import AVFoundation
import CoreGraphics
import CoreText
import ServiceManagement
import Sparkle
import SwiftUI

let ink = Color.adaptive(light: 0x202623, dark: 0xf2efeb)
let accent = Color.adaptive(light: 0xa43d1d, dark: 0xff9876)
// Keep white button labels legible independently of the accent used for text.
private let actionFill = Color(nsColor: .rgb(0xa43d1d))
let paper = Color.adaptive(light: 0xfcfaf7, dark: 0x1c1c1e)
let panel = Color.adaptive(light: 0xf2eee8, dark: 0x272629)
let secondary = Color.adaptive(light: 0x605e59, dark: 0xc2bbb5)
let stroke = Color.adaptive(light: 0xd9d3ca, dark: 0x555052)
let selection = Color.adaptive(light: 0xf9dfd0, dark: 0x482d25)
private let positive = Color.adaptive(light: 0x32614e, dark: 0x88c8a9)
let brandOrange = NSColor.rgb(0xe86438)

private extension Color {
    // AppKit resolves the color against the window's effective appearance,
    // including existing windows when macOS changes appearance mid-session.
    static func adaptive(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            .rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        })
    }
}

private extension NSColor {
    static func rgb(_ value: Int) -> NSColor {
        NSColor(srgbRed: Double(value >> 16) / 255, green: Double((value >> 8) & 255) / 255,
                blue: Double(value & 255) / 255, alpha: 1)
    }
}

func clockLabel(_ seconds: Double) -> String {
    let count = max(0, Int(seconds))
    return count < 3600 ? String(format: "%02d:%02d", count / 60, count % 60) :
        String(format: "%d:%02d:%02d", count / 3600, (count % 3600) / 60, count % 60)
}

func logoPath(_ size: CGSize, index: Int) -> Path {
    let unit = min(size.width / 26, size.height / 24)
    let h = [21.0, 15, 9][index] * unit
    let x = (1 + Double(index) * 7) * unit
    let baseline = size.height - unit
    let slant = h * 0.404
    return Path { path in
        path.move(to: CGPoint(x: x, y: baseline))
        path.addLine(to: CGPoint(x: x + 4 * unit, y: baseline))
        path.addLine(to: CGPoint(x: x + 4 * unit + slant, y: baseline - h))
        path.addLine(to: CGPoint(x: x + slant, y: baseline - h))
        path.closeSubpath()
    }
}

struct Brand: View {
    // At 16 CSS px per rem the website uses 21.12 px, weight 750 and
    // normal tracking. Ask Core Text for the same SF variation as Chromium.
    private static let wordmarkFont: Font = {
        let size: CGFloat = 21.12
        let base = NSFont.systemFont(ofSize: size) as CTFont
        let weightAxis = NSNumber(value: 0x77676874) // OpenType 'wght'
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(base),
            [kCTFontVariationAttribute: [weightAxis: 750.0]] as CFDictionary
        )
        return Font(CTFontCreateWithFontDescriptor(descriptor, size, nil))
    }()

    var body: some View {
        HStack(spacing: 10.4) {
            Canvas { ctx, size in
                for index in 0..<3 {
                    ctx.fill(logoPath(size, index: index), with: .color(index == 0 ? ink : Color(nsColor: brandOrange)))
                }
            }.frame(width: 26, height: 24).accessibilityHidden(true)
            Text("Audio2TXT").font(Self.wordmarkFont).fixedSize()
        }
    }
}

@MainActor
final class MainWindowNavigation: ObservableObject {
    @Published var showsSettings = false
    @Published var showsCapturePanel = false
}

struct MainWindowView: View {
    @ObservedObject var model: Library
    let dictation: Dictation
    let onboarding: Onboarding
    @ObservedObject var navigation: MainWindowNavigation
    let updater: SPUUpdater
    let updateSchedule: UpdateSchedule
    let restart: () -> Void
    let openSettings: () -> Void
    let backToLibrary: () -> Void
    let toggleCapturePanel: () -> Void
    let checkForUpdates: () -> Void
    @State private var restartAfterRecordingSetup = false

    private var pages: some View {
        ZStack {
            // Preserve the actual library tree so the split width, transcript
            // editor and scroll offsets survive a round trip through settings.
            LibraryView(model: model, onboarding: onboarding, openSettings: openSettings)
                .opacity(navigation.showsSettings ? 0 : 1)
                .allowsHitTesting(!navigation.showsSettings)
                .disabled(navigation.showsSettings)
                .accessibilityHidden(navigation.showsSettings)
            if navigation.showsSettings {
                SettingsView(model: model, dictation: dictation, onboarding: onboarding, updater: updater,
                             updateSchedule: updateSchedule, checkForUpdates: checkForUpdates,
                             openRecordingSetup: { model.showRecordingSetup = true },
                             backToLibrary: backToLibrary, returnToSettings: openSettings)
            }
        }
    }

    var body: some View {
        // Нижняя строка остаётся на месте при переходе в настройки. Она
        // занимает собственную высоту и не перекрывает плеер или текст.
        VStack(spacing: 0) {
            pages
            if model.isRecording {
                Divider()
                RecordingBar(panelVisible: navigation.showsCapturePanel,
                             saving: model.recordingStoppedAt != nil, percent: model.recordingSavePercent,
                             elapsed: model.recordingElapsed(at:), togglePanel: toggleCapturePanel,
                             stop: { Task { await model.stopRecording() } })
                    .environment(\.audioTextScale, model.textScale)
            }
        }
        .frame(minWidth: 820, minHeight: 540)
        // These window-level presentations may be triggered by either page
        // or by capture and network work while the menu bar is the only UI.
        .sheet(isPresented: $model.showRecordingSetup, onDismiss: {
            guard restartAfterRecordingSetup else { return }
            restartAfterRecordingSetup = false
            restart()
        }) {
            RecordingSetupView(model: model, restart: {
                // AppKit can decline termination while a modal sheet is open.
                // Ask it to terminate only after SwiftUI has dismissed the sheet.
                restartAfterRecordingSetup = true
                model.showRecordingSetup = false
            })
            .environment(\.audioTextScale, model.textScale)
        }
        .alert("Audio2TXT", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
            Button("Закрыть", role: .cancel) { model.failure = nil }
        } message: { Text(model.failure ?? "") }
    }
}

struct LibraryView: View {
    @ObservedObject var model: Library
    @ObservedObject var onboarding: Onboarding
    let openSettings: () -> Void
    @State private var edited: RenameDraft?
    @FocusState private var focusedRenameID: UUID?
    @State private var showRecentlyRemoved = false
    @State private var showSignOutConfirmation = false
    private struct RenameDraft {
        let id: UUID
        var title: String
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                // Keep the resize handle native. The minimum widths leave room
                // for both the list controls and the player in a small window.
                sidebar.frame(minWidth: 216, idealWidth: 258, maxWidth: 420)
                recordingPane.frame(minWidth: 432, maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
            }
            if let notice = model.notice {
                Divider()
                HStack {
                    Label(notice, systemImage: "checkmark.circle").audioFont(.callout)
                    Spacer()
                    if let id = model.undoRemoval {
                        Button("Отменить") { model.restoreRecording(id) }
                            .buttonStyle(ActionButtonStyle(.quiet))
                            .disabled(model.syncBusy)
                    }
                    Button { model.notice = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(ActionButtonStyle(.icon)).accessibilityLabel("Закрыть сообщение")
                }.padding(.horizontal, 18).padding(.vertical, 9)
            }
        }
        .background(paper)
        .foregroundStyle(ink)
        .tint(accent)
        .onChange(of: model.selected, initial: true) { _, selected in
            // A sidebar context menu can rename a different row. Its draft
            // belongs to the new selection and must survive the transition.
            if let edited, edited.id != selected { cancelRename() }
        }
        .alert("Выйти из аккаунта?", isPresented: $showSignOutConfirmation) {
            Button("Отмена", role: .cancel) {}
            Button("Выйти из аккаунта") { Task { await model.signOut() } }
        } message: {
            Text("Все локально сохранённые аудио и расшифровки останутся на Mac.")
        }
        .sheet(isPresented: $showRecentlyRemoved) { RecentlyRemovedView(model: model) }
        .onboardingTour(onboarding)
        .environment(\.audioTextScale, model.textScale)
    }

    @ViewBuilder private var recordingPane: some View {
        if let item = model.activeItem {
            detail(item).id(item.id)
        } else {
            ContentUnavailableView {
                Label(model.isRecording ? "Запись на Mac" : "Пока нет записей", systemImage: "waveform")
            } description: {
                Text(model.isRecording ? "Запись появится здесь после сохранения." :
                    "Запишите звук Mac и микрофона или добавьте аудио- или видеофайл.")
            } actions: {
                if !model.isRecording {
                    Button("Старт записи") { Task { await model.startRecording() } }
                        .buttonStyle(ActionButtonStyle(.primary))
                        .disabled(model.captureBusy)
                }
            }
        }
    }

    private var toolbar: some View {
        Group {
            if let account = model.account {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 13) {
                        Brand()
                        Spacer(minLength: 0)
                        syncButton
                        accountMenu(account)
                        settingsButton
                    }
                    // Large text and long addresses can exceed the minimum
                    // window width. Keep every action visible in two rows.
                    VStack(alignment: .trailing, spacing: 9) {
                        HStack {
                            Brand()
                            Spacer(minLength: 0)
                            accountMenu(account)
                            settingsButton
                        }
                        HStack(spacing: 13) { syncButton }
                    }
                }
            } else {
                HStack(spacing: 13) {
                    Brand()
                    Spacer()
                    if model.authBusy { ProgressView().controlSize(.small) }
                    Button("Войти в Audio2TXT", systemImage: "person.crop.circle") { model.signIn() }
                        .buttonStyle(ActionButtonStyle(.secondary))
                        .disabled(model.authBusy)
                    settingsButton
                }
            }
        }.padding(.horizontal, 20).padding(.vertical, 13)
    }

    private var settingsButton: some View {
        Button(action: openSettings) { Image(systemName: "gearshape") }
            .buttonStyle(ActionButtonStyle(.icon))
            .help("Настройки")
            .accessibilityLabel("Настройки")
            .onboardingTarget(.settings)
    }

    private var syncButton: some View {
        LibrarySyncButton(startedAt: model.syncStartedAt, busy: model.syncBusy, problem: model.syncProblem) {
            Task { await model.synchronize() }
        }
    }

    private func accountMenu(_ account: CloudAccount) -> some View {
        ActionMenu(.secondary, title: account.email) {
            Text("Баланс: \(model.balanceTime ?? "—")")
            Divider()
            Button("Перейти в кабинет") { model.openCabinet() }
            Button("Выйти из аккаунта") { showSignOutConfirmation = true }
                .disabled(model.syncBusy || model.authBusy)
        } label: {
            Label {
                Text(account.email).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: "person.crop.circle")
            }
            .frame(maxWidth: 180, alignment: .leading)
        }
        .help(account.email)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Записи").audioFont(.heading, weight: .semibold)
                Spacer()
                ActionMenu(.icon, title: "Добавить запись") {
                    Button("Добавить из файла", systemImage: "doc.badge.plus") {
                        Task { await model.importAudio() }
                    }
                    // isRecording remains true while the stopped tracks are
                    // being saved. Show that phase before the live recording.
                    if model.recordingStoppedAt != nil {
                        Label("Сохраняем запись…", systemImage: "waveform")
                    } else if model.isRecording {
                        Label("Идёт запись", systemImage: "record.circle.fill")
                    } else if model.captureBusy {
                        Label("Начинаем запись…", systemImage: "record.circle")
                    } else {
                        Button("Начать запись на Mac", systemImage: "record.circle") {
                            Task { await model.startRecording() }
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .help("Добавить запись")
                .onboardingTarget(.add)
            }.padding(.horizontal, 16).padding(.vertical, 15)
            // Нативный список принимает горизонтальный жест трекпада,
            // сохраняя вертикальную прокрутку и выбор записи кнопкой.
            RecordingList(addedID: model.lastAddedID) {
                ForEach(model.visibleItems) { item in
                    Button { model.selected = item.id } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(item.title).audioFont(.callout, weight: .semibold).lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                if case .waiting = model.localState(for: item) {
                                    Image(systemName: "clock").foregroundStyle(secondary)
                                        .accessibilityHidden(true)
                                } else if model.recognizing(item) {
                                    RecognitionIndicator()
                                        .accessibilityLabel("Идёт распознавание")
                                        .help(status(item) ?? "Идёт распознавание")
                                } else if let remote = model.remote(item) {
                                    // Older links were created only for finished transcripts.
                                    CabinetStatusMark(hasTranscript: remote.hasTranscript != false)
                                }
                            }
                            HStack(spacing: 5) {
                                Text(item.created, format: .dateTime.day().month(.abbreviated).hour().minute().locale(Locale(identifier: "ru")))
                                Text("·")
                                Text(clockLabel(item.duration)).monospacedDigit()
                            }.audioFont(.caption).foregroundStyle(secondary)
                            if let status = status(item) {
                                Text(status).audioFont(.caption, weight: .medium).foregroundStyle(secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(11)
                    }
                    .buttonStyle(ActionButtonStyle(.row(selected: model.selected == item.id)))
                    .accessibilityAddTraits(model.selected == item.id ? .isSelected : [])
                    .accessibilityActions { recordingActions(item) }
                    .overlay {
                        NativeRowMenu(items: recordingActions(item))
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        removeFromMacButton(item).labelStyle(.iconOnly).tint(.red)
                    }
                }
            }
            if !model.recentlyRemoved.isEmpty {
                Button { showRecentlyRemoved = true } label: {
                    // ActionFace draws the hover background and defines the hit
                    // area around the label. Expand it inside the button.
                    Label("Недавно удалённые", systemImage: "trash")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(ActionButtonStyle(.quiet))
                .padding(.horizontal, 10)
            }
            OnboardingQuickStart(onboarding: onboarding)
                .padding(.horizontal, 10)
            Divider()
            Group {
                if model.installingModels {
                    ModelProgressView(state: model.modelSetupProgress ?? ModelActivity(),
                                      cancel: model.cancelModelDownload)
                } else {
                    Button {
                        Task { await model.setupModels() }
                    } label: {
                        Label(model.modelsReady ? "Локальные модели готовы" : "Скачать локальные модели",
                              systemImage: model.modelsReady ? "checkmark.circle" : "arrow.down.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .disabled(model.modelsReady)
                    .buttonStyle(ActionButtonStyle(.quiet))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(panel)
    }

    private func status(_ item: Item) -> String? {
        if let message = model.transcriptionProgress(for: item) { return message }
        if let issue = model.cloudErrors[item.id] { return issue.title }
        if model.needsCloudStart(item) { return "Можно запустить в облаке" }
        // The cloud icon shows where the transcript is available. The subtitle
        // is reserved for an operation in progress or needing attention.
        if item.history(item.editorKey(model.account?.accountId)).conflict == true { return "Сравните правки" }
        return nil
    }

    private func detail(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                let renaming = edited?.id == item.id
                // Сохраняем высоту исходного заголовка, в том числе у двух
                // строк. Плеер не должен двигаться при вводе нового названия.
                HStack(spacing: 10) {
                    RecordingTitle(title: item.title, renaming: renaming)
                    Button { beginRename(item) } label: { Image(systemName: "pencil") }
                        .buttonStyle(ActionButtonStyle(.icon)).help("Переименовать").accessibilityLabel("Переименовать")
                    ActionMenu(.icon, title: "Действия с записью") {
                        recordingActions(item)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .help("Действия с записью")
                    Spacer()
                }
                .opacity(renaming ? 0 : 1)
                .disabled(renaming)
                .accessibilityHidden(renaming)
                .overlay(alignment: .topLeading) {
                    if renaming {
                        HStack(spacing: 10) {
                            RenameField(title: Binding(get: { edited?.title ?? "" }, set: {
                                if edited?.id == item.id { edited?.title = $0 }
                            }), save: { rename(item) }, cancel: cancelRename)
                            .frame(maxWidth: .infinity)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 4)
                            .background {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(panel)
                                    .strokeBorder(focusedRenameID == item.id ? accent : stroke)
                                    .padding(.horizontal, -6)
                            }
                            .id(item.id)
                            .focused($focusedRenameID, equals: item.id)
                            .task(id: item.id) { focusedRenameID = item.id }
                            Button("Сохранить") { rename(item) }
                                .buttonStyle(ActionButtonStyle(.primary)).keyboardShortcut(.return)
                            Button(action: cancelRename) { Image(systemName: "xmark") }
                                .buttonStyle(ActionButtonStyle(.icon))
                                .accessibilityLabel("Отменить переименование")
                        }
                    }
                }
                player(item)
                actions(item)
            }.padding(19)
            Divider()
            transcript(item)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func beginRename(_ item: Item) {
        model.selected = item.id
        if edited?.id == item.id {
            focusedRenameID = item.id
        } else {
            edited = RenameDraft(id: item.id, title: item.title)
        }
    }

    private func cancelRename() {
        focusedRenameID = nil
        edited = nil
    }

    private func rename(_ item: Item) {
        guard let edited, edited.id == item.id else { return }
        model.rename(item, title: edited.title)
        cancelRename()
    }

    private func removeFromMacButton(_ item: Item) -> some View {
        Button("В корзину", systemImage: "trash", role: .destructive) {
            model.removeFromMac(item.id)
        }
        .disabled(!model.canRemoveFromMac(item))
    }

    @ViewBuilder private func recordingActions(_ item: Item) -> some View {
        Button("Переименовать", systemImage: "pencil") { beginRename(item) }
        if model.hasLocalAudio(item) {
            Button("Показать аудио в Finder", systemImage: "folder") { model.revealAudio(item) }
        }
        Divider()
        removeFromMacButton(item)
    }

    @ViewBuilder private func player(_ item: Item) -> some View {
        if item.audioFile != nil {
            HStack(spacing: 12) {
                Button { model.play(item) } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill")
                }
                .buttonStyle(ActionButtonStyle(.playback))
                .accessibilityLabel(model.playing ? "Пауза" : "Воспроизвести")
                Text(clockLabel(model.position)).audioFont(.caption, monospacedDigits: true)
                Slider(value: Binding(get: { min(model.position, item.duration) },
                                      set: { model.setPlaybackPosition(item, time: $0) }),
                       in: 0...max(0.01, item.duration),
                       onEditingChanged: { model.editPlaybackPosition(item, editing: $0) })
                    .accessibilityLabel("Позиция воспроизведения")
                Text(clockLabel(item.duration)).audioFont(.caption, monospacedDigits: true).foregroundStyle(secondary)
            }
            .padding(9)
            .background(panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(stroke, lineWidth: 1).allowsHitTesting(false)
            }
        } else if model.remote(item)?.audio == true {
            Button("Скачать аудио", systemImage: "arrow.down.to.line") { Task { await model.download(item) } }
                .buttonStyle(ActionButtonStyle(.secondary))
                .disabled(model.syncBusy)
        } else if model.remote(item)?.hasTranscript == false {
            Label("Аудио на исходном устройстве", systemImage: "waveform")
                .audioFont(.callout).foregroundStyle(secondary)
        }
    }

    @ViewBuilder private func actions(_ item: Item) -> some View {
        let working = model.isBusy(item)
        // Карточка появляется в кабинете ещё до готовности текста. Оставляем
        // переход под плеером и при смене этапа, и после получения результата.
        let remote = model.remote(item)
        if item.recordingSource != nil || remote != nil {
            HStack(spacing: 8) {
                if let source = item.recordingSource {
                    let label = ["macOS": "Mac", "iOS": "iPhone", "Windows": "Windows", "Android": "Android"][source] ?? source
                    Text("Источник — \(label)").audioFont(.caption).foregroundStyle(secondary)
                }
                if remote != nil {
                    Spacer(minLength: 0)
                    Button("Открыть в кабинете", systemImage: "arrow.up.right.square") { model.openEditor(item) }
                        .buttonStyle(ActionButtonStyle(.secondary))
                        .fixedSize()
                }
            }
        }
        if item.audioFile != nil || model.hasCloudJob(item) || model.cloudErrors[item.id] != nil {
            let hasText = item.localText != nil || model.cabinetText(for: item) != nil
            // Expose an ongoing cloud job even if a local transcript already
            // exists. A completed recording can otherwise show the text first.
            if hasText && !working && !model.hasCloudJob(item) && model.cloudErrors[item.id] == nil {
                DisclosureGroup("Расшифровать заново") {
                    transcriptionControls(item, working: working, showTitle: false)
                }
                .disclosureGroupStyle(TranscriptionDisclosureStyle())
                .onboardingTarget(.transcribe)
            } else {
                transcriptionControls(item, working: working)
                    .onboardingTarget(.transcribe)
            }
        }
        if item.workingText(item.editorKey(model.account?.accountId)) != nil, model.account != nil, !model.hasCloudJob(item),
           remote == nil || remote?.hasTranscript == false {
            Button("Загрузить текст в Audio2TXT", systemImage: "arrow.up.to.line") { Task { await model.sendText(item) } }
                .buttonStyle(ActionButtonStyle(.secondary))
                .disabled(working || model.syncBusy)
        }
    }

    private func transcriptionControls(_ item: Item, working: Bool, showTitle: Bool = true) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        return VStack(alignment: .leading, spacing: 10) {
            if showTitle {
                Text("Расшифровать")
                    .audioFont(.section, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
            }
            if item.audioFile != nil {
                Toggle("Разделять по говорящим", isOn: $model.distinguishSpeakers)
                    .toggleStyle(.switch).controlSize(.small)
                    .help("Для следующей расшифровки на Mac или в облаке")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { transcriptionButtons(item, working: working) }
                VStack(alignment: .leading, spacing: 8) { transcriptionButtons(item, working: working) }
            }
            .buttonStyle(ActionButtonStyle(.secondary))
            // При первом запуске с кнопки «На Mac» боковая панель может быть скрыта.
            if model.installingModels && item.audioFile != nil {
                ModelProgressView(state: model.modelSetupProgress ?? ModelActivity(),
                                  cancel: model.cancelModelDownload)
            }
            if let local = model.localState(for: item) {
                LocalTranscriptionProgress(state: local) { model.cancelLocalTranscription(item.id) }
            } else if let message = model.transcriptionProgress(for: item) {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(message).audioFont(.callout).foregroundStyle(secondary)
                }.accessibilityLabel(message)
            } else if let error = model.cloudErrors[item.id] {
                switch error {
                case .failure(let title, let detail):
                    Text("\(title). \(detail)").audioFont(.callout).foregroundStyle(.red)
                case .insufficientFunds:
                    Text("Не хватает минут. После пополнения нажмите «В облаке».")
                        .audioFont(.callout).fixedSize(horizontal: false, vertical: true)
                    Button("Пополнить баланс", systemImage: "arrow.up.right.square") {
                        NSWorkspace.shared.open(model.cloud.buyMinutes())
                    }
                    .buttonStyle(ActionButtonStyle(.secondary))
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(panel.opacity(0.44), in: shape)
        .overlay {
            shape.strokeBorder(stroke, lineWidth: 1).allowsHitTesting(false)
        }
    }

    @ViewBuilder private func transcriptionButtons(_ item: Item, working: Bool) -> some View {
        if item.audioFile != nil {
            Button("На Mac", systemImage: "laptopcomputer") { Task { await model.transcribe(item) } }
                .disabled(working || model.installingModels).help("Расшифровка на этом Mac")
        }
        if item.audioFile != nil || model.hasCloudJob(item) {
            // Сохраняем кнопку при переходе к серверной обработке. Для
            // существующего задания разрешён только явный запуск после расчёта.
            let pending = model.hasCloudJob(item) && !model.needsCloudStart(item)
            Button("В облаке", systemImage: "cloud") {
                Task {
                    // Sign-in only establishes the account. Upload begins on a
                    // later explicit click so logging in cannot send audio.
                    if model.account == nil { model.signIn() }
                    else { await model.cloudTranscribe(item) }
                }
            }
            .disabled(working || pending || !model.canStartCloud)
            .help(pending ? "Облачное задание уже создано" :
                  model.account == nil ? "Войти в Audio2TXT для серверной расшифровки" :
                                         "Запустить облачную расшифровку с оплатой из баланса")
        }
    }

    @ViewBuilder private func transcript(_ item: Item) -> some View {
        let key = item.editorKey(model.account?.accountId)
        if let text = item.workingText(key) {
            TranscriptPanel(model: model, item: item, text: text, owner: key, renaming: edited != nil)
                .id(item.id.uuidString + (model.account?.accountId ?? ""))
        } else if model.localState(for: item) != nil || model.recognizing(item) {
            // Этап уже виден рядом с кнопками. Не предлагаем повторный запуск.
            Spacer(minLength: 0)
        } else {
            ContentUnavailableView("Расшифровки пока нет", systemImage: "text.quote",
                description: Text(item.audioFile == nil && model.remote(item)?.hasTranscript == false
                                  ? "Запустите расшифровку в приложении на исходном устройстве."
                                  : "Выберите обработку на Mac или в облаке Audio2TXT."))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// У системного символа наконечник выступает над окружностью, поэтому
// центр рамки символа смещён относительно центра дуги. Строим дугу
// вокруг центра квадрата — это же ось вращения во всех кадрах.
private struct SyncArrow: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let unit = min(rect.width, rect.height) / 16
        let radius = 5.8 * unit
        var path = Path()
        path.addArc(center: center, radius: radius, startAngle: .degrees(-48),
                    endAngle: .degrees(270), clockwise: false)
        let tip = CGPoint(x: center.x + unit, y: center.y - radius)
        path.addLine(to: tip)
        path.move(to: CGPoint(x: tip.x - 1.6 * unit, y: tip.y - 1.6 * unit))
        path.addLine(to: tip)
        path.addLine(to: CGPoint(x: tip.x - 1.6 * unit, y: tip.y + 1.6 * unit))
        return path
    }
}

// Индикатор находится внутри общей метки кнопки. В обеих компоновках
// панели меняется только значок, а ширина надписи остаётся прежней.
struct LibrarySyncButton: View {
    let startedAt: Date?
    let busy: Bool
    var problem: String? = nil
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.audioTextScale) private var scale

    // В покое и при обмене используем один контур и одинаковый размер.
    // Иначе значок мог бы смещаться на первом и последнем кадрах.
    private var arrow: some View {
        let side = scale.size(16)
        return SyncArrow()
            .stroke(style: StrokeStyle(lineWidth: side * 0.09, lineCap: .round, lineJoin: .round))
            .frame(width: side, height: side)
    }

    private var hint: String {
        if startedAt != nil { return "Идёт синхронизация" }
        if let problem { return "Синхронизация не завершена. \(problem)" }
        return "Синхронизировать данные и проверить облачные расшифровки"
    }

    var body: some View {
        Button(action: action) {
            Label {
                Text("Синхронизировать")
            } icon: {
                if let startedAt {
                    if reduceMotion {
                        Image(systemName: "hourglass").foregroundStyle(accent)
                    } else {
                        // Обновляем только стрелку. Отсчёт от начала обмена
                        // сохраняет угол при изменении ширины окна. В покое
                        // TimelineView исчезает вместе с подпиской на кадры.
                        TimelineView(.animation(minimumInterval: 1 / 30)) { frame in
                            let turns = frame.date.timeIntervalSince(startedAt) / 0.8
                            arrow.foregroundStyle(accent).rotationEffect(.degrees(turns * 360))
                        }
                    }
                } else if problem != nil {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(accent)
                } else {
                    arrow
                }
            }
        }
        .buttonStyle(ActionButtonStyle(.secondary))
        .fixedSize(horizontal: true, vertical: false)
        .disabled(busy)
        .accessibilityLabel(startedAt == nil ? "Синхронизировать" : "Идёт синхронизация")
        .accessibilityHint(hint)
        .help(hint)
    }
}

struct LocalTranscriptionProgress: View {
    let state: LocalTranscription.State
    let cancel: () -> Void

    var body: some View {
        // На узкой карточке или при крупном шрифте оставляем этап
        // целиком, а кнопку переносим под него отдельной строкой.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                status.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                action
            }
            VStack(alignment: .leading, spacing: 8) {
                status.fixedSize(horizontal: false, vertical: true)
                action
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var status: some View {
        HStack(spacing: 8) {
            if case .waiting = state {
                Image(systemName: "clock")
            } else {
                ProgressView().controlSize(.small)
            }
            Text(state.message).audioFont(.callout)
        }
        .foregroundStyle(secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.message)
    }

    @ViewBuilder private var action: some View {
        if let title = state.actionTitle {
            Button(title, action: cancel)
                .buttonStyle(ActionButtonStyle(.secondary))
                .fixedSize()
        }
    }
}

private struct RecognitionIndicator: View {
    @Environment(\.audioTextScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Only this small view redraws during recognition. Match the cloud's
        // alignment so switching status does not move a wrapped title.
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
            Circle().trim(from: 0, to: 0.76)
                .stroke(ink, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(reduceMotion ? -90 : phase * 360))
                .frame(width: scale.size(12), height: scale.size(12))
        }
        .frame(width: scale.size(19), height: scale.size(16))
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + scale.size(5) }
    }
}

private struct CabinetStatusMark: View {
    // Match the green to the selected row in each appearance. The solid
    // symbol also distinguishes a ready transcript independently of color.
    private static let readyTint = Color.adaptive(light: 0x186537, dark: 0x7be7ac)
    @Environment(\.audioTextScale) private var scale
    let hasTranscript: Bool

    var body: some View {
        let label = hasTranscript ? "Расшифровка в кабинете" : "Карточка в кабинете, расшифровки пока нет"
        Image(systemName: hasTranscript ? "cloud.fill" : "cloud")
            .font(.system(size: scale.size(hasTranscript ? 14 : 13), weight: hasTranscript ? .semibold : .medium))
            .foregroundStyle(hasTranscript ? Self.readyTint : secondary.opacity(0.78))
            .help(label)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }
}

extension TranscriptPanel {
    func exportMenu(_ text: Transcript, item: Item) -> some View {
        func snapshot() -> TranscriptExport {
            TranscriptExport(text, title: item.title, includeSpeakers: exportSpeakers, includeTimes: exportTimes)
        }
        return ActionMenu(.secondary, title: "Экспорт") {
            Toggle("Имена говорящих", isOn: $exportSpeakers)
            Toggle("Таймкоды в тексте", isOn: $exportTimes)
            Divider()
            ForEach(ExportFormat.allCases, id: \.self) { format in
                Button(format.rawValue.uppercased()) {
                    let document = snapshot()
                    Task { await model.saveTranscript(document, as: format) }
                }
            }
            Divider()
            Button("Копировать в буфер обмена") { model.copyTranscript(snapshot()) }
            Button("Копировать TXT-файл") { model.copyTranscriptFile(snapshot(), for: item.id) }
        } label: {
            Label("Экспорт", systemImage: "square.and.arrow.up")
        }
        .onboardingTarget(.export)
    }
}

struct TranscriptParagraphRow: View {
    let paragraph: Transcript.ReadingParagraph
    let speakers: [String: String]
    let hasAudio: Bool
    let seek: (Double) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                if !speakers.isEmpty {
                    Text(paragraph.speaker.flatMap { speakers[$0] } ?? "Говорящий не определён")
                        .audioFont(.caption, weight: .semibold).foregroundStyle(positive)
                        .lineLimit(1)
                }
                // В заголовке показываем только начало реплики. При переходе
                // используем точное время, даже если на экране целые секунды.
                let time = Double(paragraph.start) / 1000
                if hasAudio {
                    Button(clockLabel(time)) { seek(time) }
                        .buttonStyle(ActionButtonStyle(.timestamp)).help("Слушать с начала реплики")
                        .monospacedDigit().fixedSize()
                } else {
                    Text(clockLabel(time)).audioFont(.callout).foregroundStyle(secondary)
                        .monospacedDigit().fixedSize().padding(.horizontal, 5)
                }
            }
            Text(paragraph.text).audioFont(.body).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 19).padding(.vertical, 11)
    }
}

private struct RecentlyRemovedView: View {
    @ObservedObject var model: Library
    @Environment(\.dismiss) private var dismiss
    @State private var erasing: Item?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Недавно удалённые").audioFont(.title, weight: .semibold).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Готово") { dismiss() }
                    .buttonStyle(ActionButtonStyle(.secondary))
            }
            Text("Записи хранятся в корзине \(Item.trashDays) дней.")
                .audioFont(.callout).foregroundStyle(secondary)
            if model.recentlyRemoved.isEmpty {
                ContentUnavailableView("Здесь пока пусто", systemImage: "trash")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(model.recentlyRemoved) { item in
                            HStack {
                                Text(item.title).lineLimit(2)
                                Spacer()
                                Button("Восстановить") {
                                    model.restoreRecording(item.id)
                                    if model.selected == item.id { dismiss() }
                                }.buttonStyle(ActionButtonStyle(.secondary))
                                // Для общей корзины сохраняем очередь и аудио до ответа кабинета.
                                if item.sharedTrashOwner == nil {
                                    Button { erasing = item } label: { Image(systemName: "trash") }
                                        .buttonStyle(ActionButtonStyle(.icon))
                                        .help("Удалить с Mac навсегда")
                                        .accessibilityLabel("Удалить с Mac навсегда")
                                }
                            }.disabled(model.syncBusy)
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 520, height: 330)
        .background(paper).foregroundStyle(ink)
        .onAppear { model.applyTrashRetention() }
        .alert("Удалить с Mac навсегда?", isPresented: Binding(get: { erasing != nil },
               set: { if !$0 { erasing = nil } }), presenting: erasing) { item in
            Button("Удалить навсегда", role: .destructive) { model.eraseRecording(item.id) }
            Button("Отмена", role: .cancel) {}
        } message: { item in Text(item.title) }
    }
}

private struct RecordingSetupView: View {
    @ObservedObject var model: Library
    let restart: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var access = RecordingAccess.current
    @State private var askingForMicrophone = false
    @State private var returningFromSoundSettings = false
    @State private var probeID = 0
    @State private var checkingSystemAudio = false
    @State private var systemPeak: Float = 0
    @State private var heardSystemAudio = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 7) {
                Text("Настроить запись").audioFont(.section, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Text("Проверьте микрофон и звук других приложений.")
                    .audioFont(.callout).foregroundStyle(secondary)
            }
            VStack(spacing: 0) {
                permissionRow("Микрофон", icon: "mic", detail: "Ваш голос") {
                    switch access.microphone {
                    case .authorized:
                        permissionGranted
                    case .restricted:
                        Text("Ограничен macOS").audioFont(.callout).foregroundStyle(secondary)
                    case .notDetermined:
                        Button(askingForMicrophone ? "Запрашиваем…" : "Разрешить", action: requestMicrophone)
                            .buttonStyle(ActionButtonStyle(.secondary))
                            .accessibilityLabel("Разрешить доступ к микрофону")
                            .disabled(askingForMicrophone)
                    default:
                        Button("Открыть настройки") { RecordingAccess.openPrivacySettings("Privacy_Microphone") }
                            .buttonStyle(ActionButtonStyle(.secondary))
                            .accessibilityLabel("Открыть настройки микрофона")
                    }
                }
                Divider().padding(.horizontal, 14)
                permissionRow("Звук Mac", icon: "speaker.wave.2", detail: "Звук из других приложений") {
                    if checkingSystemAudio {
                        ProgressView().controlSize(.small).accessibilityLabel("Проверяем доступ к звуку Mac")
                    } else if access.systemAudio {
                        if heardSystemAudio {
                            Label("Звук есть", systemImage: "checkmark.circle")
                                .audioFont(.callout, weight: .semibold).foregroundStyle(positive)
                        } else {
                            Text("Ждём звук").audioFont(.callout).foregroundStyle(secondary)
                        }
                    } else {
                        Button(access.issue == nil && access.probeFailure == nil ? "Проверить" : "Проверить снова",
                               action: requestSystemAudio)
                            .buttonStyle(ActionButtonStyle(.secondary))
                            .accessibilityLabel("Проверить доступ к звуку Mac")
                    }
                }
                if access.systemAudio && !checkingSystemAudio {
                    // После первой услышанной фразы подтверждение остаётся
                    // видимым и на паузах. Шкала показывает текущий уровень.
                    let level = max(0, min(1, (20 * log10(Double(max(systemPeak, 0.001))) + 60) / 60))
                    ProgressView(value: level).progressViewStyle(.linear).tint(positive)
                        .accessibilityLabel("Уровень звука Mac")
                        .padding(.horizontal, 14).padding(.bottom, 14)
                }
            }
            .background(panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(stroke, lineWidth: 1).allowsHitTesting(false)
            }
            if access.issue != nil {
                Text("В разделе «Запись экрана и системного звука» разрешите Audio2TXT запись системного звука. Если вы изменили доступ, нажмите «Проверить снова».")
                    .audioFont(.callout).foregroundStyle(secondary)
                Button("Открыть настройки macOS") {
                    returningFromSoundSettings = true
                    RecordingAccess.openPrivacySettings("Privacy_ScreenCapture")
                }
                .buttonStyle(ActionButtonStyle(.secondary))
            } else if let failure = access.probeFailure {
                Text(failure).audioFont(.callout).foregroundStyle(secondary)
            } else if access.systemAudio && !heardSystemAudio {
                Text("Включите звук в другом приложении. Если шкала не двигается, проверьте доступ Audio2TXT к системному звуку.")
                    .audioFont(.caption).foregroundStyle(secondary).fixedSize(horizontal: false, vertical: true)
                Button("Открыть настройки macOS") {
                    returningFromSoundSettings = true
                    RecordingAccess.openPrivacySettings("Privacy_ScreenCapture")
                }.buttonStyle(ActionButtonStyle(.secondary))
            } else if !access.systemAudio {
                Text("Во время проверки звук не сохраняется. Доступ к изображению экрана не нужен.")
                    .audioFont(.caption).foregroundStyle(secondary)
            }
            HStack(spacing: 8) {
                Spacer()
                if access.issue != nil {
                    Button("Позже") { dismiss() }
                        .buttonStyle(ActionButtonStyle(.secondary)).keyboardShortcut(.cancelAction)
                    Button("Перезапустить Audio2TXT", action: restart)
                        .buttonStyle(ActionButtonStyle(.primary))
                } else {
                    Button(access.ready ? (heardSystemAudio ? "Готово" : "Закрыть") : "Пропустить") { dismiss() }
                        .buttonStyle(ActionButtonStyle(access.ready ? .primary : .secondary))
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(22)
        .frame(width: 500)
        .background(paper).foregroundStyle(ink)
        .onAppear {
            if let issue = model.recordingAccessIssue {
                access.applySystemProbe(.failure(issue))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            access.microphone = AVCaptureDevice.authorizationStatus(for: .audio)
            // The permission prompt itself can reactivate the app. Retry only
            // after a visit to Settings, never in response to our own prompt.
            if returningFromSoundSettings {
                returningFromSoundSettings = false
                requestSystemAudio()
            }
        }
        .task(id: probeID) {
            guard probeID > 0 else { return }
            // Run even if the passive status has not changed. Closing the
            // sheet cancels the task and discards any late response.
            do {
                try await MeetingSystemAudio.probe { peak in
                    guard !Task.isCancelled else { return }
                    if checkingSystemAudio {
                        access.applySystemProbe(.success(()))
                        model.recordingAccessIssue = nil
                        checkingSystemAudio = false
                    }
                    systemPeak = peak
                    // Порог совпадает с нижней границей видимой шкалы −60 дБ.
                    if peak > 0.001 { heardSystemAudio = true }
                }
            } catch {
                guard !Task.isCancelled else { return }
                access.applySystemProbe(.failure(error))
                model.recordingAccessIssue = access.issue
                checkingSystemAudio = false
            }
        }
    }

    private func permissionRow<Content: View>(_ title: String, icon: String, detail: String,
                                               @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(accent).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).audioFont(.body, weight: .semibold)
                Text(detail).audioFont(.caption).foregroundStyle(secondary)
            }
            Spacer(minLength: 10)
            content()
        }
        .padding(14)
    }

    private var permissionGranted: some View {
        Label("Разрешено", systemImage: "checkmark.circle")
            .audioFont(.callout, weight: .semibold).foregroundStyle(positive)
    }

    private func requestMicrophone() {
        askingForMicrophone = true
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            access.microphone = AVCaptureDevice.authorizationStatus(for: .audio)
            askingForMicrophone = false
        }
    }

    private func requestSystemAudio() {
        systemPeak = 0
        heardSystemAudio = false
        checkingSystemAudio = true
        probeID += 1
    }
}

private struct LaunchAtLoginSetting: View {
    // macOS owns the setting. Reading it again on activation reflects changes
    // made in System Settings without keeping a second copy in UserDefaults.
    @State private var status = SMAppService.mainApp.status
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Запускать при входе в macOS", isOn: Binding(get: {
                status == .enabled || status == .requiresApproval
            }, set: setLaunchAtLogin))
            .toggleStyle(.switch)
            if status == .requiresApproval {
                Text("Разрешите автозапуск Audio2TXT в системных настройках.")
                    .audioFont(.caption).foregroundStyle(.secondary)
                Button("Открыть объекты входа…") { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(ActionButtonStyle(.secondary))
            }
            if let failure {
                Text(failure).audioFont(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { status = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        failure = nil
        defer { status = service.status }
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
        } catch {
            // Some macOS releases return an error while waiting for approval.
            // In that state the explanation and link above are the next step.
            if !enabled || service.status != .requiresApproval {
                failure = "Не удалось изменить автозапуск. \(error.localizedDescription)"
            }
        }
    }
}

@MainActor
final class UpdateSchedule: ObservableObject {
    @Published var nextCheck: Date?
    // The same Sparkle cycle can outlive the settings view or start in
    // the menu bar. Keep the current phase with the app's shared schedule.
    @Published var phase: UpdatePhase?
}

struct SettingsView: View {
    private enum Section: String, CaseIterable {
        case general, dictation, dictionary, updates

        var title: String {
            switch self {
            case .general: "Основное"
            case .dictation: "Диктовка"
            case .dictionary: "Словарь"
            case .updates: "Обновления"
            }
        }

        var icon: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .dictation: "mic"
            case .dictionary: "text.book.closed"
            case .updates: "arrow.clockwise"
            }
        }
    }
    @ObservedObject var model: Library
    @ObservedObject var dictation: Dictation
    let onboarding: Onboarding
    let updater: SPUUpdater
    let updateSchedule: UpdateSchedule
    let checkForUpdates: () -> Void
    let openRecordingSetup: () -> Void
    let backToLibrary: () -> Void
    let returnToSettings: () -> Void
    @State private var section = Section.general

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button("К записям", systemImage: "chevron.left", action: backToLibrary)
                    .buttonStyle(ActionButtonStyle(.secondary))
                Text("Настройки").audioFont(.heading, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
            Divider()
            HStack(spacing: 0) {
                sectionList
                Divider()
                ScrollView {
                    sectionContent
                        .frame(maxWidth: 650)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .audioFont(.callout)
        .environment(\.audioTextScale, model.textScale)
        .background(paper).foregroundStyle(ink).tint(accent)
        .onChange(of: section) { _, _ in dictation.finishShortcutAssignment() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            dictation.finishShortcutAssignment()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            dictation.refreshAccess()
        }
        .onAppear { dictation.refreshAccess() }
        // Returning to the library keeps this window key, so resign-key
        // alone cannot disarm the shortcut assignment event monitor.
        .onDisappear { dictation.finishShortcutAssignment() }
    }

    private var sectionList: some View {
        VStack(spacing: 4) {
            ForEach(Section.allCases, id: \.self) { option in
                Button {
                    section = option
                } label: {
                    Label(option.title, systemImage: option.icon)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                }
                .buttonStyle(ActionButtonStyle(.row(selected: option == section)))
                .accessibilityAddTraits(option == section ? .isSelected : [])
            }
        }
        .padding(12)
        .frame(width: 210)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(panel)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Разделы настроек")
    }

    @ViewBuilder private var sectionContent: some View {
        switch section {
        case .general: generalSettings
        case .dictation: dictationSettings
        case .dictionary: dictionarySettings
        case .updates:
            UpdatesSettings(updater: updater, schedule: updateSchedule,
                            canRestart: model.canQuit && !dictation.inProgress, checkForUpdates: checkForUpdates)
        }
    }

    private var generalSettings: some View {
        @Bindable var statistics = UsageStatistics.shared
        return VStack(alignment: .leading, spacing: 17) {
            VStack(alignment: .leading, spacing: 7) {
                Text("Тема").audioFont(.section, weight: .semibold)
                ActionSegments("Тема", selection: $model.theme, options: AudioTheme.allCases) { $0.title }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("Размер текста").audioFont(.section, weight: .semibold)
                ActionSegments("Размер текста", selection: $model.textScale, options: AudioTextScale.allCases) { $0.title }
            }
            Divider()
            LaunchAtLoginSetting()
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Отправлять статистику", isOn: $statistics.enabled).toggleStyle(.switch)
                Text("Считаем активные установки по дням, локальные расшифровки, диктовки и ошибки. Без аудио, текста и идентификаторов.")
                    .audioFont(.caption).foregroundStyle(secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Синхронизировать автоматически", isOn: Binding(get: { model.automaticSyncEnabled },
                                                                       set: model.setAutomaticSync))
                    .toggleStyle(.switch).disabled(model.account == nil)
                Text(model.account == nil
                     ? "Войдите в Audio2TXT, чтобы включить синхронизацию."
                     : "При открытии библиотеки и затем каждые две минуты, пока она активна, синхронизируются тексты, названия, правки, словарь и общие настройки. Корзина общая и при ручной синхронизации. Аудио остаётся на Mac.")
                    .audioFont(.caption).foregroundStyle(secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Хранить аудио после расшифровки").audioFont(.section, weight: .semibold)
                    Spacer(minLength: 10)
                    ActionMenu(.secondary, title: model.audioRetention.title) {
                        Picker("Срок хранения аудио", selection: $model.audioRetention) {
                            ForEach(AudioRetention.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.pickerStyle(.inline)
                    } label: { Text(model.audioRetention.title) }
                }
                Text("По истечении срока удаляются только аудиофайлы в папке приложения. Расшифровка сохраняется.")
                    .audioFont(.caption).foregroundStyle(secondary)
            }
            Divider()
            Button("Разрешения для записи…", action: openRecordingSetup)
                .buttonStyle(ActionButtonStyle(.secondary))
            Button("Быстрый старт", systemImage: "sparkles") {
                // Start explicitly before revealing the library so entering
                // it does not display a separate automatic welcome.
                onboarding.open(onDismiss: returnToSettings)
                backToLibrary()
            }
            .buttonStyle(ActionButtonStyle(.secondary))
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var dictionarySettings: some View {
        @Bindable var dictionary = model.dictionary
        return VStack(alignment: .leading, spacing: 16) {
            dictionaryEditor("Подсказки",
                             "Помогают распознать имена и термины, но не гарантируют написание. По одной подсказке на строку.",
                             value: $dictionary.hints)
            Divider()
            dictionaryEditor("Точное написание",
                             "По одной замене на строку. Например, пул реквест = pull request.",
                             value: $dictionary.spelling)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dictionaryEditor(_ title: String, _ instructions: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).audioFont(.section, weight: .semibold).accessibilityAddTraits(.isHeader)
            Text(instructions).audioFont(.caption).foregroundStyle(secondary)
            TextEditor(text: value)
                .autocorrectionDisabled()
                .accessibilityLabel(title)
                .frame(minHeight: 105)
                .padding(4)
                .scrollContentBackground(.hidden)
                .background(panel, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var dictationSettings: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle("Включить диктовку", isOn: $dictation.preferences.enabled)
                .toggleStyle(.switch)
                .audioFont(.section, weight: .semibold)
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("Горячая клавиша").audioFont(.section, weight: .semibold)
                    Spacer(minLength: 10)
                    Button(dictation.assigningShortcut ? "Нажмите клавишу…" :
                            dictation.preferences.shortcut?.title ?? "Назначить…") {
                        dictation.assignShortcut()
                    }
                    .buttonStyle(ActionButtonStyle(.secondary))
                    .accessibilityLabel("Горячая клавиша для диктовки")
                    .accessibilityValue(dictation.preferences.shortcut?.title ?? "Не назначена")
                    .disabled(dictation.inProgress)
                }
                if let message = dictation.shortcutFeedback {
                    Text(message).audioFont(.caption).foregroundStyle(accent)
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("Способ запуска").audioFont(.section, weight: .semibold)
                ActionSegments("Способ запуска", selection: $dictation.preferences.start, options: DictationStart.allCases) {
                    $0.title
                }
                .disabled(dictation.inProgress)
                Text(dictation.preferences.start == .hold
                     ? "Отпустите клавишу, чтобы закончить."
                     : "Нажмите ту же клавишу ещё раз, чтобы закончить.")
                    .audioFont(.caption).foregroundStyle(secondary)
            }
            HStack {
                Text("Выгружать модели диктовки").audioFont(.section, weight: .semibold)
                Spacer(minLength: 10)
                ActionMenu(.secondary, title: dictation.preferences.retention.title) {
                    Picker("Выгружать модели диктовки", selection: $dictation.preferences.retention) {
                        ForEach(DictationRetention.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.inline)
                } label: { Text(dictation.preferences.retention.title) }
            }
            VStack(alignment: .leading, spacing: 7) {
                Toggle("Умное оформление", isOn: $dictation.preferences.formatDictation)
                    .audioFont(.section, weight: .semibold)
                Text("После остановки диктовки оформляет списки и абзацы, убирает повторы и исправляет оговорки.")
                    .audioFont(.caption).foregroundStyle(secondary)
            }
            if dictation.preferences.enabled {
                let needsEditor = dictation.preferences.formatDictation && !dictation.editorAvailable
                if !dictation.modelsAvailable || needsEditor {
                    if model.installingModels {
                        ModelProgressView(state: model.modelSetupProgress ?? ModelActivity(),
                                          cancel: model.cancelModelDownload)
                    } else {
                        if needsEditor && dictation.modelsAvailable {
                            Text("Пока модель не скачана, диктовка работает без оформления.")
                                .audioFont(.caption).foregroundStyle(secondary)
                        }
                        Button(dictation.modelsAvailable ? "Скачать модель оформления · 118 МБ" : "Скачать модели диктовки") {
                            Task { await model.setupModels(includeEditor: needsEditor) }
                        }.buttonStyle(ActionButtonStyle(.secondary))
                    }
                }
                if !dictation.canInsert {
                    VStack(alignment: .leading, spacing: 6) {
                        Button("Выдать универсальный доступ…") { dictation.requestInsertionAccess() }
                            .buttonStyle(ActionButtonStyle(.secondary))
                        Text("Нужен для вставки текста в другие приложения и глобальной клавиши Fn.")
                            .audioFont(.caption).foregroundStyle(secondary)
                    }
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UpdatesSettings: View {
    let updater: SPUUpdater
    @ObservedObject var schedule: UpdateSchedule
    let canRestart: Bool
    let checkForUpdates: () -> Void
    @State private var lastCheck: Date?
    @State private var canCheck = false
    @State private var automaticChecks = false
    @State private var automaticInstallation = false
    @State private var allowsAutomaticInstallation = false

    private var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        guard let build = info?["CFBundleVersion"] as? String else { return version }
        return "\(version) (\(build))"
    }

    private var nextCheckText: String {
        guard automaticChecks else { return "Выключена" }
        guard let date = schedule.nextCheck else { return "Пока не запланирована" }
        return "Около \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            LabeledContent("Версия Audio2TXT", value: version)
            LabeledContent("Последняя проверка", value: lastCheck?.formatted(date: .abbreviated, time: .shortened)
                           ?? "Ещё не проверяли")
            LabeledContent("Следующая автопроверка", value: nextCheckText)
            HStack(spacing: 12) {
                Button("Проверить обновления…", action: checkForUpdates)
                    .buttonStyle(ActionButtonStyle(.secondary))
                    .disabled(!canCheck || !canRestart)
                    .fixedSize()
                if let phase = schedule.phase {
                    HStack(spacing: 6) {
                        if phase.showsProgress {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        }
                        Text(phase.title)
                            .audioFont(.callout)
                            .foregroundStyle(secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(phase == .ready && automaticChecks && automaticInstallation
                                  ? "Для автоматической установки переключитесь в другое приложение."
                                  : phase.title)
                    }
                }
            }
            Divider()
            Toggle("Проверять обновления автоматически", isOn: Binding(get: { automaticChecks }, set: {
                updater.automaticallyChecksForUpdates = $0
            }))
            .toggleStyle(.switch)
            Toggle("Устанавливать обновления автоматически", isOn: Binding(get: { automaticChecks && automaticInstallation }, set: {
                updater.automaticallyDownloadsUpdates = $0
            }))
            .toggleStyle(.switch)
            .disabled(!automaticChecks || !allowsAutomaticInstallation)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Sparkle owns both the settings and the live availability of the
        // check button, including checks begun from the status menu.
        .onReceive(updater.publisher(for: \.lastUpdateCheckDate)) { lastCheck = $0 }
        .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
        .onReceive(updater.publisher(for: \.automaticallyChecksForUpdates)) { automaticChecks = $0 }
        .onReceive(updater.publisher(for: \.automaticallyDownloadsUpdates)) { automaticInstallation = $0 }
        .onReceive(updater.publisher(for: \.allowsAutomaticUpdates)) { allowsAutomaticInstallation = $0 }
    }
}

struct DictationBadge: View {
    struct RecoveryActions {
        let copy: () -> Void
        let dismiss: () -> Void
    }

    let phase: Dictation.Phase
    let feedback: String?
    let scale: AudioTextScale
    var recovery: RecoveryActions? = nil
    var signal: () -> DictationSignal = { DictationSignal() }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        Group {
            if let recovery {
                VStack(alignment: .leading, spacing: 3) {
                    Text(feedback ?? Dictation.insertionFailureMessage)
                        .audioFont(.callout, weight: .semibold)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 4) {
                        Button("Скопировать", systemImage: "doc.on.doc", action: recovery.copy)
                            .buttonStyle(ActionButtonStyle(.secondary))
                            .background(PanelActionArea())
                            .accessibilityLabel("Скопировать невставленный текст")
                        Spacer(minLength: 0)
                        Button(action: recovery.dismiss) { Image(systemName: "xmark") }
                            .buttonStyle(ActionButtonStyle(.icon))
                            .background(PanelActionArea())
                            .accessibilityLabel("Закрыть уведомление")
                    }
                }
            } else if phase == .listening || phase == .recognizing {
                TimelineView(.periodic(from: .now, by: reduceMotion ? 1 : 0.1)) { _ in
                    let snapshot = signal()
                    VStack(spacing: 5) {
                        HStack(spacing: 7) {
                            Image(systemName: "mic.fill").foregroundStyle(accent).accessibilityHidden(true)
                            Text("Диктовка").audioFont(.callout, weight: .semibold)
                            Spacer(minLength: 2)
                            Text(clockLabel(snapshot.elapsed))
                                .audioFont(.callout, weight: .semibold, monospacedDigits: true)
                        }
                        Group {
                            if phase == .recognizing {
                                Text("Распознаём…").audioFont(.callout).foregroundStyle(secondary)
                            } else {
                                DictationWave(levels: snapshot.levels)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: scale.size(26))
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(phase.rawValue)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "mic.fill").foregroundStyle(accent).accessibilityHidden(true)
                    Text(feedback ?? phase.rawValue)
                        .audioFont(.callout, weight: .semibold)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 13)
        .frame(width: max(217, scale.size(217)), alignment: .leading)
        .padding(.vertical, 7)
        .frame(minHeight: max(67, scale.size(67)))
        .environment(\.audioTextScale, scale)
        .foregroundStyle(ink)
        .background(paper, in: shape)
        .overlay(shape.strokeBorder(stroke.opacity(0.7), lineWidth: 0.5).allowsHitTesting(false))
    }
}

private struct DictationWave: View {
    let levels: [Float]

    var body: some View {
        Canvas { context, size in
            let step = size.width / CGFloat(DictationSignal.columns)
            // Справа текущий звук. Пока история заполняется или микрофон
            // молчит, на месте отсутствующих значений остаётся тонкая линия.
            for i in 0..<DictationSignal.columns {
                let index = i - (DictationSignal.columns - levels.count)
                let energy = index < 0 ? 0 : levels[index]
                let db = energy > 0 ? 10 * log10(Double(energy)) : -55
                let height = max(2, size.height * min(1, (db + 55) / 45))
                let column = CGRect(x: CGFloat(i) * step, y: (size.height - height) / 2,
                                    width: step * 0.64, height: height)
                context.fill(Path(roundedRect: column, cornerRadius: step / 3),
                             with: .color(accent.opacity(0.25 + 0.75 * Double(i) / Double(DictationSignal.columns))))
            }
        }
        .accessibilityHidden(true)
    }
}

// Оба таймера читают одно и то же время начала и остановки из Library.
// Скрытие мини-окна не сбрасывает отсчёт. Пока дорожки сохраняются,
// TimelineView остаётся в иерархии и показывает итоговую длительность.
private struct CaptureTimer: View {
    let elapsed: (Date) -> TimeInterval
    var compact = false
    @Environment(\.audioTextScale) private var scale

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let time = clockLabel(elapsed(context.date))
            let points: CGFloat = compact ? 17 : (time.count > 5 ? 19 : 24)
            Text(time)
                .font(.system(size: scale.size(points), weight: .semibold).monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.75)
                .accessibilityLabel("Длительность \(time)")
        }
    }
}

struct RecordingBar: View {
    let panelVisible: Bool
    let saving: Bool
    let percent: Int?
    let elapsed: (Date) -> TimeInterval
    let togglePanel: () -> Void
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if saving {
                ProgressView().controlSize(.small)
                Text(percent.map { "Сохраняем запись… \($0)%" } ?? "Сохраняем запись…")
                    .audioFont(.body, weight: .semibold, monospacedDigits: true)
            } else {
                Circle().fill(Color(nsColor: brandOrange)).frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                Text("Идёт запись").audioFont(.body, weight: .semibold)
            }
            CaptureTimer(elapsed: elapsed, compact: true)
            Spacer()
            Button(panelVisible ? "Скрыть панель" : "Показать панель",
                   systemImage: panelVisible ? "eye.slash" : "eye", action: togglePanel)
                .buttonStyle(ActionButtonStyle(.secondary))
                .help(panelVisible ? "Скрыть только плавающее окно" : "Вернуть плавающее окно")
            if !saving {
                Button("Стоп", systemImage: "stop.fill", action: stop)
                    .buttonStyle(ActionButtonStyle(.primary))
                    .accessibilityLabel("Остановить запись")
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(panel)
        .foregroundStyle(ink)
        .tint(accent)
    }
}

struct CaptureView: View {
    @ObservedObject var model: Library
    let hide: () -> Void

    var body: some View {
        CaptureCard(scale: model.textScale, levels: model.levels, saving: model.recordingStoppedAt != nil,
                    percent: model.recordingSavePercent, elapsed: model.recordingElapsed(at:),
                    hide: hide, stop: { Task { await model.stopRecording() } })
    }
}

// Панель получает только показания и две независимые команды. Её можно
// проверять с тестовым сигналом, не запрашивая доступа к экрану и микрофону.
struct CaptureCard: View {
    let scale: AudioTextScale
    let levels: MeterReading
    let saving: Bool
    let percent: Int?
    let elapsed: (Date) -> TimeInterval
    let hide: () -> Void
    let stop: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 10) {
            HStack(spacing: 7) {
                // Шесть точек подсказывают, что окно можно двигать. Тащить
                // можно и за время, и за обе шкалы, включая их подписи.
                VStack(spacing: 2.5) {
                    ForEach(0..<3) { _ in
                        HStack(spacing: 2.5) {
                            Circle().frame(width: 2.5, height: 2.5)
                            Circle().frame(width: 2.5, height: 2.5)
                        }
                    }
                }
                .foregroundStyle(secondary)
                .contentShape(Rectangle())
                .help("Перетащите панель за любое место вне кнопок")
                .accessibilityHidden(true)
                Circle().fill(saving ? secondary : Color(nsColor: brandOrange))
                    .frame(width: 9, height: 9)
                    .accessibilityLabel(saving ? "Сохранение" : "Идёт запись")
                CaptureTimer(elapsed: elapsed)
                Spacer(minLength: 0)
                Button(action: hide) {
                    Text("Скрыть")
                        .audioFont(.callout, weight: .medium)
                        .padding(.horizontal, 3)
                        .frame(height: scale.size(34))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(PanelActionArea())
                .foregroundStyle(secondary)
                .help(saving ? "Скрыть панель сохранения" : "Скрыть панель и продолжить запись")
                .fixedSize()
                if !saving {
                    Button("Стоп", systemImage: "stop.fill", action: stop)
                        .buttonStyle(ActionButtonStyle(.primary))
                        .background(PanelActionArea())
                        .fixedSize()
                        .accessibilityLabel("Остановить запись")
                        .help("Остановить запись")
                }
            }
            .frame(height: scale.size(34))
            Group {
                if saving {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(percent.map { "Сохраняем… \($0)%" } ?? "Сохраняем…")
                            .audioFont(.callout, weight: .medium, monospacedDigits: true)
                        ProgressView(value: percent.map(Double.init), total: 100)
                            .progressViewStyle(.linear)
                            .tint(accent)
                    }
                } else {
                    VStack(spacing: 6) {
                        CaptureMeter(name: "Микрофон", symbol: "mic", scale: scale,
                                     barPeak: levels.bars.microphone, numberPeak: levels.numbers.microphone)
                        CaptureMeter(name: "Звук Mac", symbol: "speaker.wave.2", scale: scale,
                                     barPeak: levels.bars.system, numberPeak: levels.numbers.system)
                    }
                }
            }
            .frame(height: scale.size(40))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: max(282, scale.size(282)))
        .background(paper, in: shape)
        .overlay(shape.strokeBorder(stroke.opacity(0.7), lineWidth: 0.5).allowsHitTesting(false))
        .foregroundStyle(ink)
        .environment(\.audioTextScale, scale)
    }
}

private struct CaptureMeter: View {
    let name: String
    let symbol: String
    let scale: AudioTextScale
    let barPeak: Float
    let numberPeak: Float

    var body: some View {
        let ratio = (decibels(barPeak) + 60) / 60
        let nearPeak = numberPeak > 0.98
        // Шкала обновляется быстрее усреднённой подписи. Первый пришедший
        // звук показываем немедленно, даже до следующего замера для подсказки.
        let silent = numberPeak == 0 && barPeak == 0
        let level = nearPeak ? "Пик" : silent ? "Нет сигнала" :
            "\(Int(decibels(numberPeak == 0 ? barPeak : numberPeak))) дБ"
        HStack(spacing: 6) {
            Image(systemName: symbol).frame(width: 16)
            Text(name).frame(width: scale.size(78), alignment: .leading)
            if silent || nearPeak {
                Spacer(minLength: 0)
                Text(level).foregroundStyle(nearPeak ? accent : secondary)
            } else {
                GeometryReader { geometry in
                    Capsule().fill(stroke)
                        .overlay(alignment: .leading) {
                            Capsule().fill(barPeak > 0.55 ? accent : positive)
                                .frame(width: geometry.size.width * ratio)
                        }
                }
                .frame(height: 6)
            }
        }
        .frame(height: scale.size(17))
        .font(.system(size: scale.size(12), weight: .medium))
        .help("\(name) · \(level)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(level)
    }

    private func decibels(_ peak: Float) -> Double {
        peak > 0 ? max(-60, min(0, 20 * log10(Double(peak)))) : -60
    }
}

struct MeetingView: View {
    @ObservedObject var model: Library
    let name: String
    let start: () -> Void
    let skip: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "mic.fill")
                .audioFont(.section, weight: .semibold)
                .foregroundStyle(accent)
                .frame(width: 36, height: 36)
                .background(selection, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Похоже, началась встреча")
                    .audioFont(.body, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Text("\(name) использует микрофон.")
                    .audioFont(.callout)
                    .foregroundStyle(secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer()
                    Button("Пропустить", action: skip)
                        .buttonStyle(ActionButtonStyle(.secondary))
                        .keyboardShortcut(.cancelAction)
                    Button("Старт записи", action: start)
                        .buttonStyle(ActionButtonStyle(.primary))
                }
                .padding(.top, 6)
            }
        }
        .padding(16)
        .frame(width: 358)
        .fixedSize(horizontal: false, vertical: true)
        .background(paper, in: shape)
        .overlay {
            shape.strokeBorder(stroke, lineWidth: 1).allowsHitTesting(false)
        }
        .foregroundStyle(ink)
        .environment(\.audioTextScale, model.textScale)
    }
}

private struct TranscriptionDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // On macOS the default disclosure can limit clicks to the chevron.
            // One real button makes the text and the rest of the row clickable.
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .frame(width: 11)
                        .accessibilityHidden(true)
                    configuration.label.audioFont(.callout, weight: .medium)
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(ActionButtonStyle(.quiet))
            .accessibilityValue(configuration.isExpanded ? "Развёрнуто" : "Свёрнуто")
            if configuration.isExpanded { configuration.content }
        }
    }
}

enum ActionRole: Equatable {
    case primary, secondary, quiet, icon, playback, timestamp
    case row(selected: Bool)
}

struct ActionButtonStyle: ButtonStyle {
    let role: ActionRole

    init(_ role: ActionRole) { self.role = role }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(ActionFace(role: role, pressed: configuration.isPressed))
    }
}

private struct ActionSegments<Value: Hashable>: View {
    private let title: String
    @Binding private var selection: Value
    private let options: [Value]
    private let label: (Value) -> String

    init(_ title: String, selection: Binding<Value>, options: [Value], label: @escaping (Value) -> String) {
        self.title = title
        _selection = selection
        self.options = options
        self.label = label
    }

    var body: some View {
        // Every segment gets the same height, scaling and focus treatment as
        // the other action buttons. Keep the selected state in accessibility.
        HStack(spacing: 4) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button { selection = option } label: {
                    Text(label(option)).frame(maxWidth: .infinity)
                }
                .buttonStyle(ActionButtonStyle(selected ? .primary : .secondary))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

private struct ActionMenu<Items: View, Trigger: View>: View {
    let role: ActionRole
    let title: String
    let items: () -> Items
    let trigger: () -> Trigger

    init(_ role: ActionRole, title: String, @ViewBuilder items: @escaping () -> Items,
         @ViewBuilder label: @escaping () -> Trigger) {
        self.role = role
        self.title = title
        self.items = items
        trigger = label
    }

    var body: some View {
        HStack(spacing: ActionLabelStyle.spacing) {
            trigger()
            if role != .icon {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
        }
        .modifier(ActionFace(role: role))
        .accessibilityHidden(true)
        // AppKit still handles the menu's native hit area, focus and keyboard
        // navigation. Only the shared face draws the trigger's layout.
        .overlay {
            NativeActionMenu(title: title, items: items())
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .fixedSize()
    }
}

private struct ActionLabelStyle: LabelStyle {
    static let spacing: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Self.spacing) {
            configuration.icon.frame(width: 14)
            configuration.title
        }
    }
}

// Use the same padding, hit area and feedback for regular and menu buttons.
private struct ActionFace: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.audioTextScale) private var textScale
    @State private var hovered = false

    let role: ActionRole
    var pressed = false

    private var appearance: (fill: Color, text: Color, outlined: Bool,
                             padding: CGFloat, width: CGFloat, height: CGFloat, radius: CGFloat) {
        switch role {
        case .primary:             (actionFill, .white, false, 12, 0, 34, 8)
        case .secondary:           (panel, ink, true, 12, 0, 34, 8)
        case .quiet:               (.clear, secondary, false, 8, 0, 30, 8)
        case .icon:                (.clear, ink, false, 0, 30, 30, 8)
        case .playback:            (selection, ink, false, 0, 34, 34, 17)
        case .timestamp:           (.clear, accent, false, 5, 0, 24, 6)
        case .row(let selected):   (selected ? selection : .clear, ink, false, 0, 0, 0, 9)
        }
    }

    func body(content: Content) -> some View {
        let a = appearance
        let shape = RoundedRectangle(cornerRadius: a.radius)
        // Keep feedback below the label so pressed/hovered actions remain
        // readable, and keep the hit area stable even in inactive panels.
        let feedback = a.text.opacity(pressed ? 0.12 : (hovered ? 0.06 : 0))
        content
            .labelStyle(ActionLabelStyle())
            .audioFont(role == .quiet ? .caption : .callout, weight: .medium)
            .foregroundStyle(a.text)
            .padding(.horizontal, a.padding)
            .frame(minWidth: a.width, minHeight: textScale.size(a.height))
            .background {
                shape.fill(a.fill).overlay { if isEnabled { shape.fill(feedback) } }
            }
            .overlay {
                if isFocused || a.outlined {
                    shape.strokeBorder(isFocused ? accent : stroke, lineWidth: isFocused ? 2 : 1)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.52)
            .onHover { hovered = $0 }
    }
}
