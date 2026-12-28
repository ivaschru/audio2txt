import ReplayKit
import SwiftUI
import CoreText
import UniformTypeIdentifiers

@main
struct Audio2TXTApp: App {
    @UIApplicationDelegateAdaptor(ModelSessionDelegate.self) private var modelSessionDelegate
    @State private var library: Library
    @State private var recordingLink: UUID?
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("audioTextScale") private var textScale = "standard"

    init() {
        let library = Library()
        library.bindRecordingActivity()
        LocalEngine.clearScratch()
        _library = State(initialValue: library)
    }

    var body: some Scene {
        WindowGroup {
            Home(library: library, recordingLink: $recordingLink)
                .environment(\.locale, Locale(identifier: "ru"))
                .transformEnvironment(\.dynamicTypeSize) { size in
                    // Preserve accessibility sizes when a small text setting
                    // arrives from a device with different screen dimensions.
                    if !size.isAccessibilitySize {
                        if textScale == "small" { size = .medium }
                        if textScale == "large" { size = .xLarge }
                    }
                }
                .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
                .onOpenURL { url in
                    Task {
                        if url.isFileURL { await library.importAudio(url) }
                        else if url.scheme == "ru.audio2txt.ios", url.host == "recording",
                                let id = UUID(uuidString: url.lastPathComponent) { recordingLink = id }
                        else if url.scheme == "ru.audio2txt.ios" { await library.handleCallback(url) }
                    }
                }
        }
    }
}

private enum Palette {
    static let paper = color(0xfcfaf7, 0x1c1c1e)
    static let card = color(0xf2eee8, 0x272629)
    static let foreground = color(0x202623, 0xf2efeb)
    static let secondary = color(0x605e59, 0xc2bbb5)
    static let accent = color(0xa43d1d, 0xff9876)
    static let action = UIColor(rgb: 0xa43d1d)
    static let stroke = color(0xd9d3ca, 0x555052)
    static let recording = color(0xb72d31, 0xff8a8b)
    static let mark = Color(uiColor: UIColor(rgb: 0xe86438))
    static func color(_ light: Int, _ dark: Int) -> Color {
        Color(uiColor: UIColor { UIColor(rgb: $0.userInterfaceStyle == .dark ? dark : light) })
    }
}
private extension UIColor {
    convenience init(rgb: Int) {
        self.init(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

private struct BrandMark: View {
    var body: some View {
        Canvas { context, size in
            let unit = min(size.width / 26, size.height / 24)
            let baseline = size.height - unit
            for index in 0..<3 {
                let height = [21.0, 15, 9][index] * unit
                let x = (1 + Double(index) * 7) * unit
                let slant = height * 0.404
                var path = Path()
                path.move(to: .init(x: x, y: baseline))
                path.addLine(to: .init(x: x + 4 * unit, y: baseline))
                path.addLine(to: .init(x: x + 4 * unit + slant, y: baseline - height))
                path.addLine(to: .init(x: x + slant, y: baseline - height))
                path.closeSubpath()
                context.fill(path, with: .color(index == 0 ? Palette.foreground : Palette.mark))
            }
        }
        .aspectRatio(26 / 24, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

private struct IconControl: View {
    let image: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 19, weight: .semibold))
                .frame(minWidth: 44, minHeight: 44)
                .background(Palette.card, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Кнопка открывает карточку именно установленной сборки. Там iOS
/// обычно показывает оба переключателя, но в Dev раздел может отсутствовать.
/// Оставляем лист открытым при переходе в Настройки и возврате в приложение.
private struct KeyboardSetup: View {
    let modelsReady: Bool
    let continueInApp: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    private let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Audio2TXT"

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("В настройках приложения откройте «Клавиатуры».")
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        } label: {
                            Label("Настройки \(name)", systemImage: "gearshape")
                                .font(.headline).frame(maxWidth: .infinity, minHeight: 40)
                        }.buttonStyle(.borderedProminent).tint(Color(uiColor: Palette.action)).foregroundStyle(.white)

                        Text("Включите «\(name)», затем «Разрешить полный доступ».")
                        Text("Так клавиатура сможет использовать модели и словарь приложения.")
                            .font(.subheadline).foregroundStyle(Palette.secondary)

                        // Ручной путь доступен и без перехода в Настройки.
                        // DisclosureGroup хранит состояние, пока открыт лист.
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Настройки → Основные → Клавиатура → Клавиатуры → Новые клавиатуры")
                                Text("Добавьте \(name). Нажмите на название клавиатуры в списке и разрешите полный доступ.")
                            }
                            .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 10)
                        } label: {
                            Text("Нет пункта «Клавиатуры»?").font(.subheadline.bold()).foregroundStyle(Palette.accent)
                                .frame(minHeight: 44)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 4)
                        .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Как диктовать").font(.title3.bold())
                        if !modelsReady {
                            Text("Сначала скачайте модели в \(name).")
                        }
                        Text("При первом запросе разрешите доступ к микрофону.")
                        Text("Удерживайте 🌐 и выберите \(name). Нажмите «Диктовать», скажите фразу и нажмите «Вставить текст».")
                        Text("Можно и удерживать «Диктовать». Отпустите кнопку, чтобы вставить текст, или смахните в сторону, чтобы отменить.")
                        if modelsReady {
                            Text("Если микрофон недоступен, начните диктовку здесь и вернитесь в поле ввода.")
                                .font(.subheadline).foregroundStyle(Palette.secondary)
                        }
                    }

                    Button(action: continueInApp) {
                        Text(modelsReady ? "Продиктовать через приложение" : "Открыть настройки моделей")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 40)
                    }.buttonStyle(.bordered)
                    Text("Речь распознаётся на iPhone. Диктовка не сохраняется в «Записях».")
                        .font(.footnote).foregroundStyle(Palette.secondary)
                }
                .foregroundStyle(Palette.foreground).tint(Palette.accent)
                .padding(.horizontal, 22).padding(.vertical, 16)
                .frame(maxWidth: 640)
            }
            .background(Palette.paper)
            .navigationTitle("Диктовка с клавиатуры").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
        }
        .presentationDetents([.large])
    }
}

struct Home: View {
    @Bindable var library: Library
    @Binding var recordingLink: UUID?
    @Environment(\.scenePhase) private var phase
    @AppStorage("retentionDays") private var retentionDays = AudioRetention.defaultDays

    @State private var path: [UUID] = []
    @State private var search = ""
    @State private var settings = false
    @State private var showTrash = false
    @State private var keyboardSetup = false
    @State private var importing = false
    @State private var meetingPicker = false
    @State private var importAfterMeeting = false
    @State private var renameItem: Recording?
    @State private var renameText = ""
    @State private var eraseItem: Recording?

    var shown: [Recording] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? library.visible : library.visible.filter { $0.title.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    BrandMark().frame(width: 26, height: 24)
                    Text("Audio2TXT").font(.title3.weight(.heavy))
                    Spacer()
                    if library.capture == nil && !library.voice.active {
                        IconControl(image: "keyboard", label: "Диктовка с клавиатуры") { keyboardSetup = true }
                    }
                    IconControl(image: "gearshape", label: "Настройки") { settings = true }
                }
                .frame(maxWidth: 640)
                .padding(.horizontal, 22)
                .padding(.top, 16)
                .padding(.bottom, 6)

                LibraryScroll(accountID: library.account?.accountId, busy: library.syncState != nil) { id in
                    await library.sync(for: id, notify: false)
                } heading: {
                    VStack(alignment: .leading, spacing: 13) {
                        if library.sessionEnded {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Сеанс Audio2TXT завершён").font(.headline)
                                Text("Войдите снова, чтобы синхронизировать записи.").font(.subheadline)
                                HStack(spacing: 18) {
                                    Button("Войти") { library.signIn() }
                                    Button("Позже") { library.sessionEnded = false }
                                }.buttonStyle(.bordered)
                            }
                            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
                        }
                        Text("Мои записи").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                            .accessibilityActions {
                                if let account = library.account {
                                    Button("Синхронизировать") {
                                        Task { await library.sync(for: account.accountId) }
                                    }
                                }
                            }
                        if !library.visible.isEmpty {
                            HStack(spacing: 10) {
                                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                                TextField("Поиск по названию", text: $search)
                                    .accessibilityLabel("Поиск по названию")
                                if !search.isEmpty {
                                    Button { search = "" } label: {
                                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Очистить поиск")
                                }
                            }
                            .padding(.leading, 14)
                            .frame(minHeight: 46)
                            .background(Palette.card, in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(Palette.secondary)
                        }
                    }
                } content: {
                    if shown.isEmpty {
                        empty.libraryRow()
                    } else {
                        recordings
                    }
                    if !library.trash.isEmpty {
                        Button { showTrash = true } label: {
                            Label("Недавно удалённые", systemImage: "trash")
                                .font(.subheadline.weight(.semibold))
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 13)
                        .libraryRow()
                    }
                }
            }
            .background(Palette.paper)
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom, spacing: 0) { controls }
            .navigationDestination(for: UUID.self) { id in
                if let item = library.item(id) {
                    RecordingDetail(library: library, item: item) {
                        renameText = item.title
                        renameItem = item
                    }
                }
            }
        }
        // Путь меняется при подтверждённом возврате, в том числе свайпом.
        // Отмена жеста и временное открытие меню экспорта оставляют путь как есть.
        .onChange(of: path) { _, stack in library.showRecording(stack.last) }
        .onChange(of: recordingLink, initial: true) { _, id in
            guard let id else { return }
            recordingLink = nil
            if library.capture?.id == id {
                path = []
            } else if let item = library.item(id), item.deletedAt == nil {
                path = [id]
            }
            settings = false
            showTrash = false
        }
        .foregroundStyle(Palette.foreground)
        .tint(Palette.accent)
        .sheet(isPresented: $keyboardSetup) {
            KeyboardSetup(modelsReady: library.modelsReady) {
                keyboardSetup = false
                if library.modelsReady {
                    Task { await library.startVoiceInput(keyboard: true) }
                } else { settings = true }
            }
        }
        .sheet(isPresented: $settings) { Settings(library: library) }
        .sheet(isPresented: $showTrash) { trash }
        .sheet(isPresented: $meetingPicker, onDismiss: {
            if importAfterMeeting { importAfterMeeting = false; importing = true }
        }) {
            // На компактном экране предупреждение о недоступном звуке
            // должно читаться целиком и при увеличенном системном шрифте.
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Микрофон и звук приложений").font(.title2.bold())
                    Text("Нажмите кнопку трансляции и включите микрофон. Audio2TXT сохранит на iPhone только звук, без видео.")
                    MeetingPicker().frame(width: 64, height: 64).frame(maxWidth: .infinity)
                    Text("Чтобы закончить, остановите трансляцию в Пункте управления и вернитесь в Audio2TXT.")
                    Text("Zoom и Google Meet").font(.headline)
                    Text("Во время звонка микрофон может быть занят, а голоса участников недоступны. Надёжнее импортировать запись встречи.")
                        .foregroundStyle(.secondary)
                    Button {
                        importAfterMeeting = true
                        meetingPicker = false
                    } label: {
                        Label("Импорт из файлов", systemImage: "folder").frame(maxWidth: .infinity, minHeight: 38)
                    }.buttonStyle(.borderedProminent).tint(Color(uiColor: Palette.action))
                    Button("Закрыть") { meetingPicker = false }.frame(maxWidth: .infinity)
                }.padding(24)
            }.presentationDragIndicator(.visible)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .movie], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let files):
                Task {
                    for file in files { await library.importAudio(file) }
                }
            case .failure(let failure): library.error = failure.localizedDescription
            }
        }
        .alert("Переименовать", isPresented: Binding(get: { renameItem != nil }, set: { if !$0 { renameItem = nil } })) {
            TextField("Название записи", text: $renameText)
            Button("Сохранить") { if let item = renameItem { library.rename(item, to: renameText) }; renameItem = nil }
            Button("Отмена", role: .cancel) { renameItem = nil }
        }
        .alert("Не удалось выполнить действие", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("ОК") { library.error = nil }
        } message: { Text(library.error ?? "") }
        .overlay(alignment: .top) {
            // Успешный обмен не требует ответа. Ошибки и прерывания записи
            // остаются в штатных предупреждениях, пока их не прочитают.
            if let receipt = library.syncReceipt {
                Text("Синхронизация завершена").font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).padding(.top, 6)
                    .allowsHitTesting(false)
                    .task(id: receipt) {
                        UIAccessibility.post(notification: .announcement, argument: "Синхронизация завершена")
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        library.dismissSyncReceipt(receipt)
                    }
            }
        }
        .alert("Audio2TXT", isPresented: Binding(get: { library.notice != nil }, set: { if !$0 { library.notice = nil } })) {
            Button("ОК") { library.notice = nil }
        } message: { Text(library.notice ?? "") }
        .alert("Удалить навсегда?", isPresented: Binding(get: { eraseItem != nil }, set: { if !$0 { eraseItem = nil } })) {
            Button("Удалить", role: .destructive) { if let item = eraseItem { library.erase(item) }; eraseItem = nil }
            Button("Отмена", role: .cancel) { eraseItem = nil }
        } message: { Text(eraseItem?.title ?? "") }
        .sheet(isPresented: Binding(get: { library.dictation != nil }, set: { if !$0 { library.dictation = nil } })) {
            NavigationStack {
                ScrollView {
                    Text(library.dictation ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(24)
                }
                .navigationTitle("Диктовка")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Готово") { library.dictation = nil } }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Скопировать") { UIPasteboard.general.string = library.dictation; library.dictation = nil }
                    }
                }
            }
        }
        .task {
            #if DEBUG && targetEnvironment(simulator)
            // Use the ordinary library and detail views with disposable data,
            // bypassing real inbox imports and retention while taking screenshots.
            if let scene = StorePreview.scene {
                if let id = StorePreview.run(library: library), scene == .transcript || scene == .export {
                    path = [id]
                }
                return
            }
            #endif
            #if AUDIO2TXT_KEYBOARD_BENCH
            if ProcessInfo.processInfo.arguments.contains("--audio2txt-keyboard-benchmark") {
                await KeyboardBenchmark.run()
                return
            }
            #endif
            #if DEBUG
            if isEngineTest {
                await launchLocalSmokeIfRequested()
                return
            }
            #endif
            library.maintenance(retentionDays: retentionDays)
            await library.openShareInbox()
            await launchLocalSmokeIfRequested()
        }
        .onChange(of: library.dictionary.value, initial: true) { _, value in
            try? DictationChannel.shared?.share(value)
        }
        .onChange(of: phase, initial: true) { _, value in
            #if DEBUG && targetEnvironment(simulator)
            if StorePreview.scene != nil { return }
            #endif
            #if DEBUG
            if isEngineTest { return }
            #endif
            #if AUDIO2TXT_KEYBOARD_BENCH
            if ProcessInfo.processInfo.arguments.contains("--audio2txt-keyboard-benchmark") { return }
            #endif
            library.setForeground(value == .active)
            if value == .active {
                UsageStatistics.shared.record(.active)
                library.maintenance(retentionDays: retentionDays)
                Task { await library.openShareInbox() }
            }
        }
        .onChange(of: library.account?.accountId) { _, _ in
            // После переключения не оставляем открытой карточку другого профиля.
            path = []
            search = ""
        }
        .onChange(of: retentionDays) { _, _ in library.maintenance(retentionDays: retentionDays) }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 16) {
            SampleWave(level: 0, active: false).frame(height: 40).accessibilityHidden(true)
            Text(search.isEmpty ? "Здесь будут ваши записи" : "Записи не найдены")
                .font(.title3.weight(.semibold))
            if search.isEmpty {
                Text("Запишите разговор или добавьте аудиофайл. Расшифровку можно сделать на iPhone.")
                    .font(.subheadline).foregroundStyle(Palette.secondary)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 22))
        .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(Palette.stroke) }
    }

    private var recordings: some View {
        // Каждая запись — самостоятельная строка List. Система сама
        // закрывает прошлую строку и отличает свайп от прокрутки и нажатия.
        ForEach(shown) { item in
            Button { path.append(item.id) } label: {
                HStack(spacing: 13) {
                    Image(systemName: library.text(for: item) != nil ? "waveform.badge.checkmark" : "waveform")
                        .font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.accent)
                        .frame(width: 42, height: 42)
                        .background(Palette.card, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.title).font(.headline).foregroundStyle(Palette.foreground).multilineTextAlignment(.leading)
                        HStack(spacing: 6) {
                            Text(clock(item.duration))
                            Text("·").accessibilityHidden(true)
                            Text(library.running[item.id] ?? library.cloudStatus[item.id]?.summary
                                 ?? item.created.formatted(date: .abbreviated, time: .shortened))
                        }.font(.caption).foregroundStyle(Palette.secondary)
                    }
                    Spacer(minLength: 4)
                    if library.waitingLocally(item.id) {
                        Image(systemName: "clock").foregroundStyle(Palette.secondary).accessibilityHidden(true)
                    } else if library.recognizing(item) {
                        ProgressView().controlSize(.small).accessibilityLabel("Идёт распознавание")
                    } else if let copy = library.cabinetCopy(item) {
                        let ready = copy.hasTranscript != false
                        Image(systemName: ready ? "cloud.fill" : "cloud")
                            .foregroundStyle(ready ? Color(uiColor: .systemGreen) : Palette.secondary)
                            .accessibilityLabel(ready ? "Расшифровка в кабинете" : "Карточка в кабинете, расшифровки пока нет")
                    }
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).accessibilityHidden(true)
                }
                .padding(11)
                .frame(minHeight: 65)
                .background(Palette.paper, in: RoundedRectangle(cornerRadius: 15))
                .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(Palette.stroke) }
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Переименовать", systemImage: "pencil") { renameText = item.title; renameItem = item }
                removeButton(item)
            }
            .libraryRow()
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                removeButton(item).labelStyle(.iconOnly).tint(.red)
            }
        }
    }

    private func removeButton(_ item: Recording) -> some View {
        Button("В корзину", systemImage: "trash", role: .destructive) {
            library.removeFromPhone(item)
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            Divider()
            if library.voice.active {
                let voice = library.voice
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Image(systemName: voice.keyboard ? "keyboard" : "mic.fill").foregroundStyle(Palette.recording)
                        switch voice.phase {
                        case .ready:
                            Text("Вернитесь к клавиатуре")
                            Spacer()
                            Text(timerInterval: Date()...max(Date(), voice.until), countsDown: true)
                                .monospacedDigit().frame(width: 65)
                        case .listening: Text("Говорите…")
                        case .decoding: ProgressView(); Text("Распознаём на iPhone…")
                        case .result: Text("Текст готов")
                        case .failed: Text("Повторите фразу")
                        }
                    }.font(.headline)
                    if voice.keyboard && voice.phase == .ready {
                        Text("Смахните вправо по нижнему краю экрана. Дождитесь надписи «Говорите…» в панели Audio2TXT.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button { voice.stop() } label: {
                            Text(voice.keyboard ? "Выключить диктовку" : "Отмена")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }.buttonStyle(.bordered)
                        if !voice.keyboard && voice.phase == .listening {
                            Button { voice.finish() } label: {
                                Text("Готово").frame(maxWidth: .infinity, minHeight: 44)
                            }.buttonStyle(.borderedProminent).tint(Color(uiColor: Palette.action)).foregroundStyle(.white)
                        }
                    }
                }.padding(.horizontal, 20).padding(.vertical, 14).frame(maxWidth: 640)
            } else if let capture = library.capture {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Circle().fill(Palette.recording).frame(width: 8, height: 8).accessibilityHidden(true)
                        Text(capture.paused ? "На паузе" : "Идёт запись")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(clock(capture.elapsed)).monospacedDigit().font(.title2.weight(.semibold))
                    }
                    SampleWave(level: capture.level, active: !capture.paused).frame(height: 32).accessibilityHidden(true)
                    HStack(spacing: 12) {
                        Button { library.pauseOrResume() } label: {
                            Label(capture.paused ? "Продолжить" : "Пауза", systemImage: capture.paused ? "play.fill" : "pause.fill")
                                .frame(maxWidth: .infinity, minHeight: 45)
                        }.buttonStyle(.bordered)
                        Button { library.stopCapture() } label: {
                            Label("Стоп", systemImage: "stop.fill").frame(maxWidth: .infinity, minHeight: 45)
                        }.buttonStyle(.borderedProminent).tint(Color(uiColor: Palette.action)).foregroundStyle(.white)
                    }.font(.subheadline.weight(.semibold))
                }.padding(.horizontal, 20).padding(.vertical, 15).frame(maxWidth: 640)
            } else {
                HStack(spacing: 12) {
                    Button { Task { await library.startCapture() } } label: {
                        Label("Начать запись на iPhone", systemImage: "mic.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 48)
                    }.buttonStyle(.borderedProminent).tint(Color(uiColor: Palette.action)).foregroundStyle(.white)
                    Menu {
                        Button("Импорт из файлов", systemImage: "folder") { importing = true }
                        Button("Микрофон и звук приложений", systemImage: "waveform") { meetingPicker = true }
                        Button("Диктовка", systemImage: "text.bubble") { Task { await library.startVoiceInput(keyboard: false) } }
                    } label: {
                        Image(systemName: "plus").font(.system(size: 20, weight: .semibold))
                            .frame(width: 54, height: 54)
                            .background(Palette.card, in: RoundedRectangle(cornerRadius: 14))
                    }.accessibilityLabel("Импорт или диктовка")
                }.padding(.horizontal, 20).padding(.top, 11).padding(.bottom, 9).frame(maxWidth: 640)
            }
        }.frame(maxWidth: .infinity).background(Palette.paper)
    }

    private var trash: some View {
        NavigationStack {
            List(library.trash) { item in
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.title).font(.headline)
                    HStack {
                        Button("Восстановить") { library.restore(item) }.buttonStyle(.bordered)
                        // Удаление строки до обмена уничтожило бы и очередь переноса.
                        if item.sharedTrashOwner == nil {
                            Button("Удалить", role: .destructive) { eraseItem = item }.buttonStyle(.bordered)
                        }
                    }.font(.subheadline)
                }.padding(.vertical, 5)
            }
            .navigationTitle("Недавно удалённые")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Готово") { showTrash = false } } }
        }
    }

    #if DEBUG
    private var isEngineTest: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("--audio2txt-editor-smoke") || arguments.contains("--audio2txt-keyboard-smoke") || arguments.contains("--audio2txt-playback-smoke") || arguments.contains("--audio2txt-vad-smoke") || arguments.contains("--audio2txt-overlap-smoke")
    }
    #endif

    private func launchLocalSmokeIfRequested() async {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--audio2txt-overlap-smoke") { await OverlapSmoke.run() }
        if arguments.contains("--audio2txt-vad-smoke") { await DictationSmoke.run() }
        #if targetEnvironment(simulator)
        if arguments.contains("--audio2txt-editor-smoke") {
            let raw = "напиши мне завтра если будет время"
            let list = "Список покупок. Первое — стол. Второе — стул."
            let a = await PhraseEditor.apply(raw, enabled: true)
            let b = await PhraseEditor.apply(raw, enabled: false)
            let c = await PhraseEditor.apply(list, enabled: true)
            let passed = a == "Напиши мне завтра, если будет время." && b == raw &&
                c == "Список покупок:\n1. Стол.\n2. Стул."
            try? Data((passed ? "OK" : "FAIL").utf8)
                .write(to: URL.cachesDirectory.appending(path: "editor-smoke.txt"))
            return
        }
        if arguments.contains("--audio2txt-keyboard-smoke") { await VoiceInput.smoke(in: library) }
        if arguments.contains("--audio2txt-playback-smoke") { await IntegrationSmoke.runPlayback(library: library) }
        if arguments.contains("--audio2txt-account-smoke") { await IntegrationSmoke.runAccountDeletion(library: library) }
        if arguments.contains("--audio2txt-queue-smoke") { await IntegrationSmoke.runQueue(library: library) }
        if arguments.contains("--audio2txt-smoke") { await IntegrationSmoke.run(library: library) }
        if arguments.contains("--audio2txt-recording-smoke") { await IntegrationSmoke.runRecordingActivity(library: library) }
        #endif
        #endif
    }
}

private struct SampleWave: View {
    var level: Double
    var active: Bool
    var body: some View {
        GeometryReader { proxy in
            let values = [0.26, 0.48, 0.32, 0.76, 0.57, 0.93, 0.61, 0.38, 0.70, 0.48, 0.26, 0.38, 0.22, 0.48, 0.34, 0.70, 0.95, 0.56, 0.74, 0.45, 0.31, 0.50, 0.26, 0.38, 0.20]
            HStack(spacing: 4) {
                ForEach(values.indices, id: \.self) { i in
                    Capsule()
                        .fill(active ? Palette.recording.opacity(i.isMultiple(of: 3) ? 0.5 : 0.88) : Palette.accent.opacity(0.35))
                        .frame(maxWidth: 4)
                        .frame(height: max(4, proxy.size.height * values[i] * (active ? max(0.16, level) : 1)))
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}

func clock(_ seconds: Double) -> String {
    let value = Int(max(0, seconds.isFinite ? seconds : 0))
    return value >= 3_600 ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
        : String(format: "%02d:%02d", value / 60, value % 60)
}

private struct TranscriptReadingView: View {
    let transcript: Transcript
    let search: String
    let item: Recording
    let library: Library
    @State private var paragraphs: [Transcript.Cue] = []

    var body: some View {
        // Выбор до фильтра сохраняет исходные таймкоды при поиске.
        let playing = paragraphs.playingIndex(at: library.playing == item.id ? library.playbackClock : nil)
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(paragraphs.indices, id: \.self) { index in
                let paragraph = paragraphs[index]
                // Поиск видит целую фразу, даже если слова лежат по разные стороны таймкода.
                let speaker = paragraph.speaker.flatMap { transcript.speakers[$0] } ?? ""
                if search.isEmpty || paragraph.text.localizedCaseInsensitiveContains(search)
                    || speaker.localizedCaseInsensitiveContains(search) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 9) {
                            if let id = paragraph.speaker, let label = transcript.speakers[id] {
                                Text(label).font(.caption.weight(.semibold))
                                    .foregroundStyle(Palette.secondary)
                            }
                            let seconds = Double(paragraph.start) / 1000
                            if item.audioFile != nil {
                                Button { library.play(item, from: seconds) } label: {
                                    Text(clock(seconds)).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                                }.font(.caption.monospacedDigit().weight(.semibold))
                                    .accessibilityHint("Слушать с начала реплики")
                            } else {
                                Text(clock(seconds)).font(.caption.monospacedDigit())
                            }
                        }
                        Text(paragraph.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 7)
                    .background {
                        if playing == index {
                            Palette.accent.opacity(0.12)
                                .overlay(alignment: .leading) { Palette.accent.frame(width: 3) }
                                .padding(.horizontal, -10)
                        }
                    }
                    Divider().overlay(Palette.stroke)
                }
            }
        }
        // Плеер обновляется чаще документа. Собираем реплики при замене текста,
        // включая сохранение ручной разбивки и синхронизацию правок.
        .onChange(of: transcript, initial: true) { _, value in
            paragraphs = value.joinedCues
        }
    }
}

// В режиме со скрытой системной панелью UIKit блокирует интерактивный
// возврат. Оставляем его штатный переход и оба распознавателя, меняя
// только условие начала жеста на время показа конкретной записи.
private struct RecordingBackSwipe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private var saved: [(gesture: UIGestureRecognizer, delegate: UIGestureRecognizerDelegate?, enabled: Bool)] = []

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            // При отменённом свайпе этот метод вызывается повторно.
            // Не заменяем сохранённые делегаты ссылкой на самих себя.
            guard saved.isEmpty, let nav = navigationController else { return }
            var gestures = [nav.interactivePopGestureRecognizer]
            if #available(iOS 26, *) { gestures.append(nav.interactiveContentPopGestureRecognizer) }
            for case let gesture? in gestures {
                saved.append((gesture, gesture.delegate, gesture.isEnabled))
                gesture.delegate = self
                gesture.isEnabled = true
            }
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let nav = navigationController, nav.viewControllers.count > 1,
                  nav.transitionCoordinator == nil else { return false }
            // Жест от края имеет собственное направление. Для жеста по всей
            // карточке не перехватываем вертикальную прокрутку текста.
            guard gesture !== nav.interactivePopGestureRecognizer,
                  let pan = gesture as? UIPanGestureRecognizer else { return true }
            let speed = pan.velocity(in: nav.view)
            let rtl = nav.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            return (rtl ? -speed.x : speed.x) > abs(speed.y)
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Перемотка вправо должна оставаться у ползунка плеера.
            var target = touch.view
            while let current = target {
                if current is UISlider { return false }
                target = current.superview
            }
            return true
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            // Во время жеста пользователь ещё может вернуться в карточку.
            // Восстанавливаем настройки списка только после завершения перехода.
            for entry in saved where entry.gesture.delegate === self {
                entry.gesture.delegate = entry.delegate
                entry.gesture.isEnabled = entry.enabled
            }
            saved.removeAll()
        }
    }
}

private struct RecordingDetail: View {
    @Bindable var library: Library
    let item: Recording
    let rename: () -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @AppStorage("distinguishSpeakers") private var speakers = true
    @State private var expanded = false
    @AppStorage("exportTimes") private var includeTimes = false
    @AppStorage("exportSpeakers") private var includeSpeakers = true
    @State private var search = ""
    @State private var showExport = false
    @State private var audioExport: RecordingAudioExport?
    @State private var preparingAudioExport = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 21) {
                Text(item.title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                if item.audioFile != nil {
                    audio
                    audioFileActions
                }
                if let source = item.recordingSource {
                    let label = ["macOS": "Mac", "iOS": "iPhone"][source] ?? source
                    Text("Источник – \(label)").font(.caption).foregroundStyle(Palette.secondary)
                }
                if item.audioFile == nil, let copy = library.cabinetCopy(item) {
                    if copy.audio {
                        Button("Скачать аудио", systemImage: "arrow.down.circle") { Task { await library.downloadAudio(item) } }
                    } else if library.text(for: item) == nil && !library.recognizing(item) {
                        Text("Аудио осталось на исходном устройстве. Запустите расшифровку там, и текст появится здесь после синхронизации.")
                            .foregroundStyle(Palette.secondary)
                    }
                }
                if let busy = library.running[item.id] {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            if library.waitingLocally(item.id) {
                                Image(systemName: "clock").accessibilityHidden(true)
                            } else {
                                ProgressView()
                            }
                            Text(busy).font(.subheadline)
                        }.frame(minHeight: 44)
                        if let action = library.localAction(item.id) {
                            Button(action) { library.cancelLocalTranscription(item.id) }
                                .buttonStyle(.bordered).frame(minHeight: 44)
                        }
                    }
                } else if case .processing(let stage) = library.cloudStatus[item.id] {
                    HStack { ProgressView(); Text(stage) }
                } else {
                    if case .message(let text) = library.cloudStatus[item.id] {
                        Text(text).font(.subheadline)
                    }
                    if item.audioFile != nil {
                        if library.text(for: item) != nil, library.cloudStatus[item.id] == nil,
                           library.account.flatMap({ item.jobs[$0.accountId] }) == nil, library.modelActivity == nil {
                            DisclosureGroup("Расшифровать заново", isExpanded: $expanded) { recognition }
                                .font(.headline)
                        } else {
                            recognition
                        }
                    } else if let owner = library.account?.accountId, item.jobs[owner] != nil {
                        cloudButton
                    }
                }
                if let transcript = library.text(for: item) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Расшифровка").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            Spacer()
                            Button("Экспорт", systemImage: "square.and.arrow.up") { showExport = true }
                                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44).accessibilityLabel("Экспорт")
                        }
                        TranscriptActions(library: library, item: item, transcript: transcript)
                        TextField("Найти в расшифровке", text: $search)
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .background(Palette.card, in: RoundedRectangle(cornerRadius: 12))
                        TranscriptReadingView(transcript: transcript, search: search,
                                              item: item, library: library)
                    }
                }
            }
            .frame(maxWidth: 660, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.paper)
        // Панель UINavigationBar анимируется отдельно при возврате к списку.
        // Обе кнопки принадлежат карточке и едут вместе с ней, даже если
        // пользователь остановил свайп на полпути и вернул запись на экран.
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .top, spacing: 0) { recordingHeader }
        .background { RecordingBackSwipe().allowsHitTesting(false) }
        .sheet(isPresented: $showExport) {
            if let transcript = library.text(for: item) {
                ExportSheet(exporter: TranscriptExport(transcript, title: item.title,
                                                      includeSpeakers: includeSpeakers, includeTimes: includeTimes),
                            transcript: transcript, title: item.title, includeTimes: $includeTimes, includeSpeakers: $includeSpeakers)
            }
        }
        .sheet(item: $audioExport) { export in
            RecordingAudioExportSheet(export: export) { error in
                audioExport = nil
                if let error { library.error = error.localizedDescription }
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        .onAppear {
            if StorePreview.scene == .export {
                includeTimes = true
                showExport = true
            }
        }
        #endif
    }

    private var recordingHeader: some View {
        HStack(spacing: 0) {
            Button { dismiss() } label: {
                headerIcon("chevron.backward")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Назад")
            .accessibilityIdentifier("recording.back")
            Spacer()
            Menu {
                Button("Переименовать", systemImage: "pencil", action: rename)
                if let copy = library.cabinetCopy(item) {
                    Button("Открыть в кабинете", systemImage: "arrow.up.right.square") { openURL(copy.hasTranscript == false ? library.cabinetURL() : library.editorURL(copy.id)) }
                    if copy.audio && item.audioFile == nil {
                        Button("Скачать аудио", systemImage: "arrow.down.circle") { Task { await library.downloadAudio(item) } }
                    }
                }
                if let id = library.account?.accountId, library.text(for: item) != nil, library.cabinetCopy(item)?.hasTranscript != true, library.cabinetCopy(item)?.text == nil {
                    Button("Отправить текст в кабинет", systemImage: "icloud.and.arrow.up") {
                        Task { await library.sendText(item, for: id) }
                    }
                }
                Button("В корзину", systemImage: "trash", role: .destructive) {
                    // Pop only after the index has committed the move to Trash.
                    if library.removeFromPhone(item) { dismiss() }
                }
            } label: {
                headerIcon("ellipsis.circle")
            }
            .accessibilityLabel("Действия с записью")
            .accessibilityIdentifier("recording.actions")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Palette.paper)
    }

    @ViewBuilder
    private func headerIcon(_ name: String) -> some View {
        let icon = Image(systemName: name)
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(Color.primary)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        if #available(iOS 26, *) {
            icon.glassEffect(.regular.interactive(), in: Circle())
        } else {
            icon.background(Palette.card, in: Circle())
        }
    }

    private var audio: some View {
        HStack(spacing: 12) {
            Button { library.play(item) } label: {
                Image(systemName: library.playing == item.id ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 48, height: 48)
                    .background(Palette.card, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel(library.playing == item.id ? "Пауза" : "Воспроизвести")
            VStack(alignment: .leading, spacing: 2) {
                Slider(value: Binding(get: { library.playbackID == item.id ? library.playbackClock : 0 },
                    set: { library.seek(item, to: $0) }),
                    in: 0...max(1, item.duration),
                    onEditingChanged: { library.scrub(item, editing: $0) })
                    .accessibilityLabel("Позиция в записи")
                HStack {
                    Text(clock(library.playbackID == item.id ? library.playbackClock : 0))
                    Spacer()
                    Text(clock(item.duration))
                }.font(.caption.monospacedDigit()).foregroundStyle(Palette.secondary)
            }
        }
    }

    private var audioFileActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 9) {
                saveAudioButton
                shareAudioButton
            }
            VStack(spacing: 9) {
                saveAudioButton
                shareAudioButton
            }
        }
        .buttonStyle(.bordered)
        .disabled(preparingAudioExport)
    }

    private var saveAudioButton: some View {
        Button {
            exportAudio(.save)
        } label: {
            Label("Сохранить аудио", systemImage: "square.and.arrow.down")
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private var shareAudioButton: some View {
        Button {
            exportAudio(.share)
        } label: {
            Label("Поделиться аудио", systemImage: "square.and.arrow.up")
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private func exportAudio(_ action: RecordingAudioExport.Action) {
        preparingAudioExport = true
        Task {
            defer { preparingAudioExport = false }
            do {
                let file = try await library.prepareAudioExport(item.id)
                audioExport = RecordingAudioExport(file: file, action: action)
            } catch {
                library.error = error.localizedDescription
            }
        }
    }

    private var recognition: some View {
        VStack(alignment: .leading, spacing: 10) {
            if library.text(for: item) == nil { Text("Расшифровать").font(.headline) }
            Toggle("Разделять по говорящим", isOn: $speakers).font(.subheadline)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) { localButton; cloudButton }
                VStack(spacing: 9) { localButton; cloudButton }
            }
            if let state = library.modelActivity {
                ModelProgressView(state: state, cancel: library.cancelModelDownload)
            }
        }.padding(15)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 18))
    }

    private var localButton: some View {
        let needsDownload = !library.modelsReady || (speakers && !library.speakerModelReady)
        return Button {
            let separateSpeakers = speakers
            Task { await library.transcribe(item, speakers: separateSpeakers, download: needsDownload) }
        } label: {
            Label(needsDownload ? (library.modelsReady ? "Докачать для разделения по говорящим" : "Скачать модели") : "На iPhone", systemImage: "iphone")
                .frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.borderedProminent).tint(Color(uiColor: Palette.action)).foregroundStyle(.white)
            .disabled(library.modelActivity != nil)
    }

    private var cloudButton: some View {
        let owner = library.account?.accountId
        let job = owner.flatMap { library.item(item.id)?.jobs[$0] }
        let resume = owner.flatMap { library.readyJob(item.id, owner: $0) }
        let checking = job != nil && resume == nil
        return Button {
            guard let account = library.account else {
                library.signIn()
                return
            }
            let upload = job == nil ? speakers : nil
            Task { await library.cloudTranscribe(item, for: account.accountId, speakers: upload, resume: resume) }
        } label: {
            Label(checking ? "Проверить статус" : "В облаке", systemImage: "icloud")
                .frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.bordered)
    }
}

private struct RecordingAudioExport: Identifiable {
    enum Action { case save, share }

    var id: URL { file }
    let file: URL
    let action: Action
}

private struct RecordingAudioExportSheet: UIViewControllerRepresentable {
    let export: RecordingAudioExport
    let finished: (Error?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finished: finished) }

    func makeUIViewController(context: Context) -> UIViewController {
        switch export.action {
        case .save:
            // The chosen file is a copy. The recording remains in the library.
            let picker = UIDocumentPickerViewController(forExporting: [export.file], asCopy: true)
            picker.delegate = context.coordinator
            return picker
        case .share:
            let activity = UIActivityViewController(activityItems: [export.file], applicationActivities: nil)
            activity.completionWithItemsHandler = { _, _, _, error in finished(error) }
            return activity
        }
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finished: (Error?) -> Void

        init(finished: @escaping (Error?) -> Void) { self.finished = finished }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finished(nil) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finished(nil) }
    }
}

private struct DeleteAccount: View {
    let library: Library
    let accountID: String
    let email: String
    @Binding var result: String?
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(email).font(.headline)
                    Text("Аккаунт, записи и тексты в облаке будут удалены без возможности восстановления. Ссылки и сеансы на всех устройствах перестанут работать.")
                    Text("На iPhone останутся локальные записи и расшифровки. Сервис сохранит документы о платежах.")
                }
                Section {
                    SecureField("Пароль от Audio2TXT", text: $password)
                        .textContentType(.password)
                    if let failure { Text(failure).foregroundStyle(.red) }
                    if busy { ProgressView("Удаление…") }
                    else {
                        Button("Удалить аккаунт навсегда", role: .destructive) {
                            busy = true
                            failure = nil
                            Task {
                                defer { password = ""; busy = false }
                                do {
                                    result = try await library.deleteAccount(for: accountID, password: password)
                                    dismiss()
                                } catch is URLError {
                                    failure = "Нет подтверждения от сервера. Проверьте подключение и повторите запрос."
                                } catch { failure = error.localizedDescription }
                            }
                        }.disabled(password.isEmpty)
                    }
                }.disabled(busy)
            }
            .navigationTitle("Удалить аккаунт?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("Отмена") { dismiss() }.disabled(busy)
            } }
        }
        .interactiveDismissDisabled(busy)
    }
}

private struct Settings: View {
    @AppStorage("smartFormatting", store: PhraseEditor.preferences) private var smartFormatting = true
    // Capture only the identity displayed in the confirmation, never a token.
    private struct Target: Identifiable { let id: String; let email: String }
    @State private var target: Target?
    @State private var deletionResult: String?
    @Bindable var library: Library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("audioTextScale") private var textScale = "standard"
    @AppStorage("retentionDays") private var retentionDays = AudioRetention.defaultDays
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink("Словарь") { DictionarySettings(dictionary: library.dictionary) }
                }
                Section("Распознавание на iPhone") {
                    if let state = library.modelActivity {
                        ModelProgressView(state: state, cancel: library.cancelModelDownload)
                    } else if library.modelsReady && library.speakerModelReady {
                        Label("Модели готовы", systemImage: "checkmark.circle")
                    } else if library.modelsReady {
                        Label("Распознавание речи готово", systemImage: "checkmark.circle")
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Для разделения по говорящим")
                            Button("Докачать " + library.missingSpeakerModels.joined(separator: " и ")) {
                                Task { await library.downloadModels() }
                            }.buttonStyle(.borderless)
                        }
                    } else {
                        Button("Скачать локальные модели") { Task { await library.downloadModels() } }
                    }
                }
                Section {
                    Toggle("Умное оформление", isOn: $smartFormatting)
                    if smartFormatting && !library.editorReady && library.modelActivity == nil {
                        Button(library.modelsReady ? "Скачать модель оформления · 118 МБ" : "Скачать модели диктовки") {
                            Task { await library.downloadModels(includeSpeakers: false, includeEditor: true) }
                        }
                        if library.modelsReady {
                            Text("Пока модель не скачана, диктовка работает без оформления.").font(.footnote)
                        }
                    }
                } header: {
                    Text("Диктовка")
                } footer: {
                    Text("После остановки диктовки оформляет списки и абзацы, убирает повторы и исправляет оговорки. Работает на iPhone и в клавиатуре Audio2TXT.")
                }
                Section {
                    @Bindable var statistics = UsageStatistics.shared
                    Toggle("Отправлять статистику", isOn: $statistics.enabled)
                } header: {
                    Text("Статистика")
                } footer: {
                    Text("Для улучшения Audio2TXT отправляем на audio2txt.ru одно открытие в день, число успешных расшифровок на iPhone, диктовок через «+» и ошибок. Без аудио, текста и данных аккаунта. Клавиатуру не учитываем.")
                }
                Section("Кабинет Audio2TXT") {
                    if let account = library.account {
                        Text(account.email)
                        LabeledContent("Баланс", value: library.balanceTime ?? "—")
                            .task(id: account.accountId) { library.refreshBalance() }
                        Button("Открыть кабинет") { openURL(library.cabinetURL()) }
                        Button("Синхронизировать") {
                            Task { await library.sync(for: account.accountId) }
                        }.disabled(library.syncState != nil)
                        if library.syncReceipt != nil {
                            Label("Синхронизация завершена", systemImage: "checkmark.circle").font(.footnote)
                        }
                        Text("Потяните список записей вниз, чтобы синхронизировать данные с личным кабинетом.")
                            .font(.footnote).foregroundStyle(Palette.secondary)
                        Toggle("Автосинхронизация", isOn: Binding(
                            get: { library.automaticSyncEnabled },
                            set: { library.setAutomaticSync($0, for: account.accountId) }
                        ))
                        Text("При открытии и каждые две минуты, пока приложение активно, синхронизируются карточки записей, тексты, названия, правки, словарь и общие настройки. Корзина общая и при ручной синхронизации. Аудио остаётся на iPhone.")
                            .font(.footnote).foregroundStyle(Palette.secondary)
                        Text("После выхода записи с этого iPhone останутся на нём. Записи из кабинета появятся снова при входе в тот же аккаунт.")
                            .font(.footnote).foregroundStyle(Palette.secondary)
                        Button("Выйти") { Task { await library.signOut() } }
                        Button("Удалить аккаунт", role: .destructive) {
                            target = Target(id: account.accountId, email: account.email)
                        }
                    } else {
                        if library.sessionEnded { Text("Сеанс Audio2TXT завершён.").font(.footnote) }
                        Button("Войти в Audio2TXT") { library.signIn() }
                    }
                    if let deletionResult { Text(deletionResult) }
                }
                Section("Приложение") {
                    NavigationLink("Конфиденциальность") {
                        List {
                            Section("На iPhone") {
                                Text("Записи и тексты остаются на устройстве, пока вы не отправите их в кабинет или не поделитесь ими. Для локального распознавания нужен доступ к сети только при загрузке моделей.")
                                Text("По умолчанию аудио хранится 365 дней после расшифровки. Срок можно изменить в настройках. Запись из «Недавно удалённых» можно восстановить в течение семи дней.")
                            }
                            Section("Статистика") {
                                Text("В настройках можно отключить отправку статистики на этом iPhone. На audio2txt.ru сохраняются только общие итоги по дням. В отчёт не входят IP-адрес, идентификатор устройства, словарь и содержимое записей.")
                            }
                            Section("В облаке") {
                                Text("Когда вы выбираете «В облаке», Audio2TXT загружает на audio2txt.ru аудиодорожку, название, дату записи и параметры обработки. Приложение передаёт словарь и запускает расшифровку с оплатой из баланса аккаунта.")
                                Text("Синхронизация передаёт названия, тексты с правками, метки говорящих, таймкоды, словарь и общие настройки. Удаление и восстановление записей из кабинета передаются на другие устройства при следующей синхронизации.")
                            }
                            Section {
                                Link("Обработка данных на audio2txt.ru", destination: URL(string: "https://audio2txt.ru/audio/conditions#service-privacy")!)
                            }
                        }.navigationTitle("Конфиденциальность").navigationBarTitleDisplayMode(.inline)
                    }
                    Picker("Тема", selection: $appearance) {
                        Text("Системная").tag("system"); Text("Светлая").tag("light"); Text("Тёмная").tag("dark")
                    }
                    Picker("Размер текста", selection: $textScale) {
                        Text("Мелкий").tag("small")
                        Text("Стандартный").tag("standard")
                        Text("Крупный").tag("large")
                    }
                    Picker("Хранить аудио после расшифровки", selection: $retentionDays) {
                        Text("1 день").tag(1)
                        Text("7 дней").tag(7)
                        Text("30 дней").tag(30)
                        Text("365 дней").tag(365)
                        Text("Никогда не удалять").tag(0)
                    }
                }
            }
            .sheet(item: $target) { selected in
                DeleteAccount(library: library, accountID: selected.id, email: selected.email, result: $deletionResult)
            }
            .navigationTitle("Настройки")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }
}

private struct DictionarySettings: View {
    @Bindable var dictionary: DictionarySync

    var body: some View {
        Form {
            Section {
                editor("Точное написание", text: $dictionary.spelling)
            } header: {
                Text("Точное написание")
            } footer: {
                Text("По одной замене на строку. Например, пул реквест = pull request.")
            }
        }
        .navigationTitle("Словарь")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
    }

    private func editor(_ title: String, text: Binding<String>) -> some View {
        TextEditor(text: text)
            .frame(minHeight: 95)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityLabel(title)
    }
}

private struct ExportSheet: View {
    let exporter: TranscriptExport
    let transcript: Transcript
    let title: String
    @Binding var includeTimes: Bool
    @Binding var includeSpeakers: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var file: URL?
    @State private var error: String?

    private var current: TranscriptExport {
        .init(transcript, title: title, includeSpeakers: includeSpeakers, includeTimes: includeTimes)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Имена говорящих", isOn: $includeSpeakers)
                    Toggle("Таймкоды в тексте", isOn: $includeTimes)
                }
                Section("Формат файла") {
                    ForEach(ExportFormat.allCases, id: \.self) { format in
                        Button(format.rawValue.uppercased()) {
                            do {
                                let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
                                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                                let target = folder.appending(path: current.fileName).appendingPathExtension(format.rawValue)
                                try current.data(for: format).write(to: target, options: .atomic)
                                file = target
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                    if let file { ShareLink(item: file) { Label("Поделиться \(file.pathExtension.uppercased())", systemImage: "square.and.arrow.up") } }
                }
                Section { Button("Скопировать текст") { UIPasteboard.general.string = current.plainText; dismiss() } }
                if let error { Section { Text(error).foregroundStyle(Palette.recording) } }
            }
            .navigationTitle("Экспорт")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }
}

// Карточки рисуют свою рамку. Системный List оставляет под ней
// стандартное действие удаления и создаёт строки по мере прокрутки.
private enum LibraryLayout {
    // Край системной корзины находится в 10 pt от края самого List.
    // Общий отступ карточек и поиска оставляем 22 pt. Выносим разницу
    // наружу, чтобы и открытая кнопка оказалась на той же вертикали.
    static let margin: CGFloat = 22
    static let actionInset: CGFloat = 10
}

private extension View {
    func libraryRow() -> some View {
        self.listRowInsets(EdgeInsets(top: 0, leading: LibraryLayout.margin,
                                      bottom: 0, trailing: LibraryLayout.actionInset))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

// Шапка остаётся над прокруткой. При вытягивании список сам освобождает
// место сверху. Подсказка лежит поверх этого зазора и не меняет ни высоту
// списка, ни смещение, по которому мы определяем готовность к обновлению.
private struct LibraryScroll<Heading: View, Content: View>: View {
    let accountID: String?
    let busy: Bool
    let refresh: (String) async -> Void
    @ViewBuilder let heading: () -> Heading
    @ViewBuilder let content: () -> Content
    @State private var distance: CGFloat = 0
    @State private var refreshing = false
    // У стрелки и индикатора загрузки одна ось, в 18 пунктах от шапки.
    // Высота подписи влияет только на порог при крупном системном шрифте.
    private let indicatorHeight: CGFloat = 36
    @State private var labelHeight: CGFloat = 0
    private var threshold: CGFloat { max(84, indicatorHeight + labelHeight + 8) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if refreshing {
                ProgressView("Синхронизация").labelsHidden()
                    .frame(height: indicatorHeight)
            }
            List {
                // У заголовка один наблюдатель вертикального жеста на весь
                // список. На карточках нет конкурирующих DragGesture.
                heading()
                    .padding(.top, 16)
                    .padding(.bottom, 13)
                    .background {
                        if let accountID {
                            SyncPull(distance: $distance, threshold: threshold) {
                                guard !busy else { return }
                                refreshing = true
                                Task {
                                    defer { refreshing = false }
                                    await refresh(accountID)
                                }
                            }
                        }
                    }
                    .libraryRow()
                content()
            }
            .listStyle(.plain)
            .listRowSpacing(9)
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, 25, for: .scrollContent)
            .padding(.trailing, LibraryLayout.margin - LibraryLayout.actionInset)
            .frame(maxWidth: 684)
            .scrollBounceBehavior(.always, axes: .vertical)
            .overlay(alignment: .top) {
                if distance > 0, !busy, !refreshing, accountID != nil {
                    let progress = min(1, distance / threshold)
                    // Сначала центр следует за серединой открывшегося зазора,
                    // затем остаётся на месте. Подпись всегда под стрелкой.
                    // Замена всей разметки через ViewThatFits сдвигала центр
                    // вверх в момент, когда начинал помещаться скрытый текст.
                    let reveal = min(1, distance / indicatorHeight)
                    VStack(spacing: 0) {
                        Image(systemName: "arrow.clockwise")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(Palette.accent)
                            .rotationEffect(.degrees(reduceMotion ? 0 : (progress - 1) * 270))
                            .scaleEffect(reveal)
                            .frame(height: indicatorHeight)
                            .offset(y: (reveal - 1) * indicatorHeight / 2)
                            .opacity(reveal)
                            .accessibilityHidden(true)
                        Text("Отпустите, чтобы синхронизировать данные с личным кабинетом")
                            .font(.footnote)
                            .foregroundStyle(Palette.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                labelHeight = $0
                            }
                            .opacity(distance >= threshold ? 1 : 0)
                            .accessibilityHidden(distance < threshold)
                    }
                    .padding(.horizontal, 18)
                    .frame(maxWidth: .infinity, alignment: .top)
                    .allowsHitTesting(false)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: refreshing)
        .onChange(of: accountID) { distance = 0 }
        .onDisappear { distance = 0 }
    }
}

// UIScrollView уже обрабатывает жест. Наблюдаем его, чтобы подпись
// «Отпустите» и запуск использовали один порог и не было второго запроса
// от конкурирующего распознавателя при отпускании.
private struct SyncPull: UIViewRepresentable {
    @Binding var distance: CGFloat
    let threshold: CGFloat
    var refresh: () -> Void

    func makeUIView(context: Context) -> Observer { Observer() }
    func updateUIView(_ view: Observer, context: Context) { view.pull = self }
    static func dismantleUIView(_ view: Observer, coordinator: ()) { view.detach() }

    final class Observer: UIView {
        weak var scroll: UIScrollView?
        var pull: SyncPull?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard window != nil else { return }
            var parent = superview
            while let view = parent, !(view is UIScrollView) { parent = view.superview }
            scroll = parent as? UIScrollView
            scroll?.panGestureRecognizer.addTarget(self, action: #selector(drag))
        }

        func detach() {
            scroll?.panGestureRecognizer.removeTarget(self, action: #selector(drag))
            scroll = nil
        }

        @objc private func drag(_ gesture: UIPanGestureRecognizer) {
            guard let scroll, let pull else { return }
            // Измеряем только вытягивание за верхний край, исключая safe area.
            // Скролл из середины списка сам по себе обновление не запускает.
            let distance = -scroll.contentOffset.y - scroll.adjustedContentInset.top
            switch gesture.state {
            case .changed: pull.distance = max(0, distance)
            case .ended:
                let ready = pull.distance >= pull.threshold
                pull.distance = 0
                if ready { pull.refresh() }
            case .cancelled, .failed, .began: pull.distance = 0
            default: break
            }
        }
    }
}

// Системная кнопка запускает видимый диалог ReplayKit. Разрешения,
// переключатель микрофона и остановка принадлежат iOS.
private struct MeetingPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        picker.preferredExtension = Bundle.main.bundleIdentifier! + ".MeetingBroadcast"
        picker.showsMicrophoneButton = true
        return picker
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
