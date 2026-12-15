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
    let checkForUpdates: () -> Void
    @State private var restartAfterRecordingSetup = false

    var body: some View {
        ZStack {
            // Preserve the actual library tree so the split width, transcript
            // tab and scroll offsets survive a round trip through settings.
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
    @State private var tab = TextTab.local
    @State private var removal: PendingRemoval?
    @State private var showRecentlyRemoved = false
    @State private var showSignOutConfirmation = false
    private struct RenameDraft {
        let id: UUID
        var title: String
    }

    private struct PendingRemoval {
        let item: Item
        let target: Library.CabinetRemoval
        let includeMac: Bool

        var title: String { includeMac ? "Удалить с Mac и из кабинета?" : "Удалить из кабинета?" }
        var message: String {
            let cloud = item.links[target.accountID]?.audio == true ? "аудио и расшифровка" : "расшифровка"
            let local = includeMac ? "На Mac запись попадёт в «Недавно удалённые»." : "Копия на Mac останется доступна."
            return "«\(item.title)»\n\nИз кабинета будут удалены \(cloud). \(local)"
        }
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
        .frame(minWidth: 820, minHeight: 540)
        .onChange(of: model.selected, initial: true) { _, selected in
            // A sidebar context menu can rename a different row. Its draft
            // belongs to the new selection and must survive the transition.
            if let edited, edited.id != selected { cancelRename() }
            tab = model.activeItem?.localText == nil || model.automaticSyncEnabled ? .cabinet : .local
        }
        .onChange(of: model.activeItem.flatMap { model.remote($0)?.version }) {
            if model.automaticSyncEnabled { tab = .cabinet }
        }
        .onChange(of: model.activeItem?.localText, initial: true) {
            guard let owner = model.account?.accountId else { return }
            if model.activeItem?.pendingEdits?[owner]?.document != nil { tab = .local }
        }
        .alert(removal?.title ?? "Удалить запись?", isPresented: Binding(get: { removal != nil },
               set: { if !$0 { removal = nil } }), presenting: removal) { pending in
            Button("Удалить", role: .destructive) {
                Task {
                    await model.removeFromCabinet(pending.item.id, target: pending.target, includeMac: pending.includeMac)
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: { pending in Text(pending.message) }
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
                Label("Пока нет записей", systemImage: "waveform")
            } description: {
                Text("Запишите звук Mac и микрофона или добавьте аудио- или видеофайл.")
            } actions: {
                Button(model.isRecording ? "Остановить запись" : "Старт записи") {
                    Task {
                        if model.isRecording { await model.stopRecording() }
                        else { await model.startRecording() }
                    }
                }
                .buttonStyle(ActionButtonStyle(.primary))
                .disabled(model.captureBusy)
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
        Button("Синхронизировать", systemImage: "arrow.trianglehead.clockwise") {
            Task { await model.synchronize() }
        }
        .buttonStyle(ActionButtonStyle(.secondary))
        .fixedSize(horizontal: true, vertical: false)
        .disabled(model.syncBusy)
        .help("Синхронизировать данные и проверить облачные расшифровки")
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
            List {
                ForEach(model.visibleItems) { item in
                    Button { model.selected = item.id } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(item.title).audioFont(.callout, weight: .semibold).lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                if let remote = model.remote(item) {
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
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .defaultScrollAnchor(.top)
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
                    ModelSetupProgressView(progress: model.modelSetupProgress)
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
        if let message = model.working[item.id] { return message }
        if model.cloudErrors[item.id] != nil { return "Ошибка расшифровки в облаке" }
        if model.needsCloudStart(item) { return "Можно запустить в облаке" }
        // The cloud icon shows where the transcript is available. The subtitle
        // is reserved for an operation in progress or needing attention.
        return model.cloudProgress(for: item)
    }

    private func detail(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                let renaming = edited?.id == item.id
                // The original title keeps its line count and the player stays
                // in place while editing. Match the rounded field’s vertical
                // inset in the label and let its leading inset extend into
                // the margin, so focus never moves the title down or right.
                HStack(spacing: 10) {
                    Text(item.title).audioFont(.title, weight: .semibold).lineLimit(2)
                        .padding(.vertical, 4)
                        .textSelection(.enabled).accessibilityAddTraits(.isHeader)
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
                            TextField("Название записи", text: Binding(get: { edited?.title ?? "" }, set: {
                                if edited?.id == item.id { edited?.title = $0 }
                            }))
                            .audioFont(.title, weight: .semibold)
                            .textFieldStyle(.roundedBorder)
                            .padding(.leading, -6)
                            .focused($focusedRenameID, equals: item.id)
                            .task(id: item.id) { focusedRenameID = item.id }
                            .onSubmit { rename(item) }
                            .onExitCommand(perform: cancelRename)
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
        Button(model.usesSharedTrash(item) ? "В корзину" : "Удалить с Mac", systemImage: "trash", role: .destructive) {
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
        if !model.automaticSyncEnabled, let target = model.cabinetRemoval(for: item) {
            Button("Удалить из кабинета…", role: .destructive) {
                removal = PendingRemoval(item: item, target: target, includeMac: false)
            }.disabled(!model.canRemoveFromCabinet(item))
            Button("Удалить с Mac и из кабинета…", role: .destructive) {
                removal = PendingRemoval(item: item, target: target, includeMac: true)
            }.disabled(!model.canRemoveFromCabinet(item))
        }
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
        } else {
            Label("Локальная копия текста", systemImage: "doc.text").audioFont(.callout).foregroundStyle(secondary)
        }
    }

    @ViewBuilder private func actions(_ item: Item) -> some View {
        let working = model.working[item.id] != nil
        if let source = item.recordingSource {
            let label = ["macOS": "Mac", "iOS": "iPhone", "Windows": "Windows", "Android": "Android"][source] ?? source
            Text("Источник — \(label)").audioFont(.caption).foregroundStyle(secondary)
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
        if model.remote(item) != nil {
            Button("Открыть в кабинете", systemImage: "arrow.up.right.square") { model.openEditor(item) }
                .buttonStyle(ActionButtonStyle(.secondary))
        }
        if item.localText != nil, model.account != nil, !model.hasCloudJob(item),
           model.remote(item) == nil || model.remote(item)?.hasTranscript == false {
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
            if let message = model.working[item.id] {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(message).audioFont(.callout).foregroundStyle(secondary)
                }.accessibilityLabel(message)
            } else if let error = model.cloudErrors[item.id] {
                Text(error).audioFont(.callout).foregroundStyle(.red)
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
        if model.needsCloudStart(item) || (item.audioFile != nil && !model.hasCloudJob(item)) {
            Button("В облаке", systemImage: "cloud") {
                Task {
                    // Sign-in only establishes the account. Upload begins on a
                    // later explicit click so logging in cannot send audio.
                    if model.account == nil { model.signIn() }
                    else { await model.cloudTranscribe(item) }
                }
            }
            .disabled(working || !model.canStartCloud)
            .help(model.account == nil ? "Войти в Audio2TXT для серверной расшифровки" :
                                         "Запустить облачную расшифровку с оплатой из баланса")
        }
    }

    @ViewBuilder private func transcript(_ item: Item) -> some View {
        let cabinet = model.cabinetText(for: item)
        if let text = (tab == .cabinet ? cabinet ?? item.localText : item.localText ?? cabinet) {
            // Сразу после синхронизации версии совпадают, выбирать пока нечего.
            TranscriptPanel(model: model, item: item, text: text,
                            hasVersions: item.localText != nil && cabinet != nil && item.localText != cabinet,
                            tab: $tab)
        } else {
            ContentUnavailableView("Расшифровки пока нет", systemImage: "text.quote",
                description: Text(item.audioFile == nil && model.remote(item)?.hasTranscript == false
                                  ? "Запустите расшифровку в приложении на исходном устройстве."
                                  : "Выберите обработку на Mac или в облаке Audio2TXT."))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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

private enum TextTab { case local, cabinet }

// Плеер обновляет библиотеку десять раз в секунду. Панель не наблюдает
// за позицией плеера, поэтому пересобирает реплики только при изменении
// своих входных данных. При смене версии текст и его метки меняются вместе.
private struct TranscriptPanel: View {
    let model: Library
    let item: Item
    let text: Transcript
    let hasVersions: Bool
    @Binding var tab: TextTab
    @AppStorage("exportSpeakers") private var exportSpeakers = true
    @AppStorage("exportTimes") private var exportTimes = false

    var body: some View {
        let paragraphs = text.readingParagraphs
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Расшифровка").audioFont(.section, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Text("· Реплик: \(paragraphs.count)").audioFont(.callout).foregroundStyle(secondary)
                Spacer()
                exportMenu(text, item: item)
            }
            if hasVersions {
                ActionSegments("Версия", selection: $tab, options: [.local, .cabinet]) {
                    $0 == .local ? "На Mac" : "Из кабинета"
                }.frame(maxWidth: 238)
            }
        }.padding(.horizontal, 19).padding(.vertical, 12)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(paragraphs, id: \.cues.startIndex) { paragraph in
                    TranscriptParagraphRow(paragraph: paragraph, speakers: text.speakers,
                                           hasAudio: item.audioFile != nil) { time in
                        model.seek(item, time: time, autoplay: true)
                    }
                    Divider().padding(.horizontal, 19).opacity(0.75)
                }
            }
        }
        .id(tab)
    }

    private func exportMenu(_ text: Transcript, item: Item) -> some View {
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

private struct TranscriptParagraphRow: View {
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
            Text("Через \(Item.trashDays) дней записи удаляются с Mac навсегда.")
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
                                Button { erasing = item } label: { Image(systemName: "trash") }
                                    .buttonStyle(ActionButtonStyle(.icon))
                                    .help("Удалить с Mac навсегда")
                                    .accessibilityLabel("Удалить с Mac навсегда")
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

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 7) {
                Text("Настроить запись").audioFont(.section, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Text("Дайте Audio2TXT доступ к микрофону и звуку Mac, чтобы записывать обе дорожки.")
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
                        permissionGranted
                    } else {
                        Button(access.issue == nil && access.probeFailure == nil ? "Разрешить" : "Проверить снова",
                               action: requestSystemAudio)
                            .buttonStyle(ActionButtonStyle(.secondary))
                            .accessibilityLabel("Проверить доступ к звуку Mac")
                    }
                }
            }
            .background(panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(stroke, lineWidth: 1).allowsHitTesting(false)
            }
            if access.issue != nil {
                Text(access.issue == .restartRequired
                     ? "macOS показывает, что доступ есть, но не разрешила начать захват. Перезапустите Audio2TXT."
                     : "macOS не дала Audio2TXT доступ к звуку. Включите приложение в разделе «Запись экрана и системного звука».")
                    .audioFont(.callout).foregroundStyle(secondary)
                Text("Если переключатель уже включён, удалите Audio2TXT из списка разрешений и через «+» добавьте заново ту копию, которую запускаете. Затем перезапустите приложение.")
                    .audioFont(.caption).foregroundStyle(secondary)
                Button("Открыть настройки macOS") {
                    returningFromSoundSettings = true
                    RecordingAccess.openPrivacySettings("Privacy_ScreenCapture")
                }
                .buttonStyle(ActionButtonStyle(.secondary))
            } else if let failure = access.probeFailure {
                Text(failure).audioFont(.callout).foregroundStyle(secondary)
            } else if !access.systemAudio {
                Text("macOS называет это разрешение «Запись экрана и системного звука». Audio2TXT сохраняет только аудио.")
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
                    Button(access.ready ? "Готово" : "Пропустить") { dismiss() }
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
            let result: Result<Void, Error>
            do {
                _ = try await Recorder.captureDisplay()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            access.applySystemProbe(result)
            model.recordingAccessIssue = access.issue
            checkingSystemAudio = false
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
        VStack(alignment: .leading, spacing: 17) {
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
                Toggle("Синхронизировать автоматически", isOn: Binding(get: { model.automaticSyncEnabled },
                                                                       set: model.setAutomaticSync))
                    .toggleStyle(.switch).disabled(model.account == nil)
                Text(model.account == nil
                     ? "Войдите в Audio2TXT, чтобы включить синхронизацию."
                     : "При открытии библиотеки и затем каждые две минуты, пока она активна, синхронизируются тексты, названия, правки, словарь и общие настройки. Корзина общая для всех устройств. Аудио остаётся на Mac.")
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
            Text("Словарь работает при диктовке и расшифровке записей. При синхронизации и запуске облачной расшифровки отправим его на audio2txt.ru.")
                .audioFont(.caption).foregroundStyle(secondary)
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
                Text("Выгружать модель").audioFont(.section, weight: .semibold)
                Spacer(minLength: 10)
                ActionMenu(.secondary, title: dictation.preferences.retention.title) {
                    Picker("Выгружать модель", selection: $dictation.preferences.retention) {
                        ForEach(DictationRetention.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.inline)
                } label: { Text(dictation.preferences.retention.title) }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("Вставка текста").audioFont(.section, weight: .semibold)
                ActionSegments("Вставка текста", selection: $dictation.preferences.insertion,
                               options: DictationInsertion.allCases) { $0.title }
            }
            if dictation.preferences.enabled {
                if !dictation.modelsAvailable {
                    if model.installingModels {
                        ModelSetupProgressView(progress: model.modelSetupProgress)
                    } else {
                        Button("Скачать локальную модель") { Task { await model.setupModels() } }
                            .buttonStyle(ActionButtonStyle(.secondary))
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

private struct ModelSetupProgressView: View {
    let progress: ModelSetupProgress?

    private var detail: String {
        guard let progress else { return "Подготовка компонентов…" }
        let count = "Файлов готово: \(progress.completed) из \(progress.total)"
        guard let bytes = progress.receivedBytes, bytes > 0 else { return count }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return "\(count) · \(size)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Загрузка моделей…").audioFont(.callout, weight: .medium)
            if let progress {
                ProgressView(value: Double(progress.completed), total: Double(progress.total))
            } else {
                ProgressView()
            }
            Text(detail).audioFont(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(progress?.fileName ?? detail)
        .accessibilityElement(children: .combine)
    }
}

final class DictationBadgeHostingView: NSHostingView<DictationBadge> {
    // Begin dragging on the first click even while the destination app is active.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct DictationBadge: View {
    struct RecoveryActions {
        let copy: () -> Void
        let dismiss: () -> Void
    }

    private static let verticalPadding: CGFloat = 10
    private static let actionRowHeight: CGFloat = 32
    // Include the gap in both layouts so showing Copy doesn't move the
    // badge. The gap stays draggable, outside the buttons' hit area.
    private static let recoverySpacing: CGFloat = 12
    static var actionAreaHeight: CGFloat { verticalPadding + actionRowHeight }

    let phase: Dictation.Phase
    let feedback: String?
    let scale: AudioTextScale
    var recovery: RecoveryActions? = nil

    var body: some View {
        ZStack(alignment: .leading) {
            // Reserve the recovery layout from the start. At the bottom edge
            // an increase in the card's size would otherwise move its top.
            VStack(alignment: .leading, spacing: Self.recoverySpacing) {
                label(Dictation.partialInsertionFailureMessage, icon: "waveform")
                Color.clear.frame(height: Self.actionRowHeight)
            }
            .hidden()
            .accessibilityHidden(true)

            if let recovery {
                VStack(alignment: .leading, spacing: Self.recoverySpacing) {
                    label(feedback ?? Dictation.insertionFailureMessage, icon: "waveform")
                    HStack {
                        Button("Скопировать", systemImage: "doc.on.doc", action: recovery.copy)
                            .buttonStyle(ActionButtonStyle(.secondary))
                            .accessibilityLabel("Скопировать невставленный текст")
                        Spacer()
                        Button(action: recovery.dismiss) { Image(systemName: "xmark") }
                            .buttonStyle(ActionButtonStyle(.icon))
                            .accessibilityLabel("Закрыть уведомление")
                    }
                    .frame(height: Self.actionRowHeight)
                }
            } else {
                label(feedback ?? phase.rawValue, icon: phase == .listening ? "mic.fill" : "waveform")
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, Self.verticalPadding)
        .frame(width: 310, alignment: .leading)
        .environment(\.audioTextScale, scale)
        .foregroundStyle(ink)
        .background(paper, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(stroke, lineWidth: 1))
    }

    private func label(_ message: String, icon: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            Text(message)
                .audioFont(.callout, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CaptureView: View {
    @ObservedObject var model: Library

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Circle().fill(accent).frame(width: 6, height: 6).accessibilityHidden(true)
                        Text(saveStatus)
                            .audioFont(.caption, weight: .semibold)
                            .foregroundStyle(accent)
                    }
                    if let stopped = model.recordingStoppedAt {
                        timer(at: stopped)
                    } else {
                        TimelineView(.periodic(from: .now, by: 1)) { timer(at: $0.date) }
                    }
                }
                Spacer(minLength: 0)
                Button("Стоп", systemImage: "stop.fill") { Task { await model.stopRecording() } }
                    .buttonStyle(ActionButtonStyle(.primary))
                    .accessibilityLabel("Остановить запись")
                    .help("Остановить запись")
                    .disabled(model.captureBusy)
            }

            let meterPanel = RoundedRectangle(cornerRadius: 10)
            VStack(alignment: .leading, spacing: 9) {
                CaptureMeter(name: "Микрофон", symbol: "mic",
                             barPeak: model.levels.bars.microphone, numberPeak: model.levels.numbers.microphone)
                CaptureMeter(name: "Звук Mac", symbol: "speaker.wave.2",
                             barPeak: model.levels.bars.system, numberPeak: model.levels.numbers.system)
            }
            .padding(11)
            .background(panel, in: meterPanel)
            .overlay { meterPanel.strokeBorder(stroke, lineWidth: 1).allowsHitTesting(false) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(width: 322)
        .background(paper)
        .foregroundStyle(ink)
        .environment(\.audioTextScale, model.textScale)
    }

    private var saveStatus: String {
        if let percent = model.recordingSavePercent { return "Сохраняем… \(percent)%" }
        return model.captureBusy ? "Сохраняем…" : "Идёт запись"
    }

    private func timer(at atTime: Date) -> some View {
        let time = clockLabel(model.recordingElapsed(at: atTime))
        return Text(time).audioFont(.timer, weight: .semibold, monospacedDigits: true)
            .accessibilityLabel("Длительность \(time)")
    }
}

private struct CaptureMeter: View {
    let name: String
    let symbol: String
    let barPeak: Float
    let numberPeak: Float

    var body: some View {
        let ratio = (decibels(barPeak) + 60) / 60
        let nearPeak = numberPeak > 0.98
        let level = nearPeak ? "Пик" : numberPeak == 0 ? "Нет сигнала" : "\(Int(decibels(numberPeak))) дБ"
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(name, systemImage: symbol)
                    .labelStyle(ActionLabelStyle())
                    .audioFont(.callout, weight: .medium)
                Spacer(minLength: 8)
                Text(level)
                    .audioFont(.caption, monospacedDigits: true)
                    .foregroundStyle(nearPeak ? accent : secondary)
            }
            GeometryReader { geometry in
                Capsule().fill(stroke)
                    .overlay(alignment: .leading) {
                        // The track follows live peaks. Text keeps the slower
                        // reading from the capture engine so the dB stays legible.
                        Rectangle().fill(barPeak > 0.55 ? accent : positive)
                            .frame(width: geometry.size.width * ratio)
                    }
                    .clipShape(Capsule())
            }
            .frame(height: 5)
        }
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
