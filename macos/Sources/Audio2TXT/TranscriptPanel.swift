import SwiftUI

// The parent observes playback ten times per second. Keep the reading view,
// focus, selection and undo stack scoped to the recording and signed-in user.
struct TranscriptPanel: View {
    let model: Library
    let item: Item
    let text: Transcript
    let owner: String
    let renaming: Bool
    @State private var playing: Int?
    @AppStorage("exportSpeakers") var exportSpeakers = true
    @AppStorage("exportTimes") var exportTimes = false
    @State private var editing = false
    @State private var active: Int?
    @State private var searching = false
    @State private var query = ""
    @FocusState private var searchFocus: Bool
    @State private var undo = [Transcript]()
    @State private var typingAt: Int?
    @State private var lastChange: Transcript?
    @State private var dialog: TranscriptDialog?
    @State private var error: String?

    private var history: TranscriptHistory { item.history(owner) }
    private var remote: Transcript? { item.cachedDocument(owner)?.editable }

    var body: some View {
        let doc = text.editable
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = doc.cues.indices.filter { i in
            let row = doc.cues[i]
            return term.isEmpty || row.text.localizedCaseInsensitiveContains(term)
                || (row.speaker.flatMap { doc.speakers[$0] }?.localizedCaseInsensitiveContains(term) == true)
                || (editing && active == i && !searchFocus)
        }
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { heading(doc); Spacer(); controls(doc) }
                VStack(alignment: .leading, spacing: 6) { heading(doc); HStack { controls(doc) } }
            }
            if searching {
                HStack {
                    TextField("Текст или имя говорящего", text: $query)
                        .textFieldStyle(.roundedBorder).focused($searchFocus)
                        .onAppear { searchFocus = true }
                        .onExitCommand { closeSearch() }
                    Text("\(visible.count) из \(doc.cues.count)").foregroundStyle(secondary).monospacedDigit()
                    Button(action: closeSearch) { Image(systemName: "xmark") }
                        .accessibilityLabel("Закрыть поиск").buttonStyle(ActionButtonStyle(.icon))
                }
            }
            feedback(doc)
        }
        .padding(.horizontal, 19).padding(.vertical, 10)
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if visible.isEmpty {
                        Text("Совпадений нет").foregroundStyle(secondary).padding(19)
                    }
                    ForEach(visible, id: \.self) { i in
                        VStack(spacing: 0) {
                            if editing && active == i {
                                CueEditor(doc: doc, index: i, duration: item.durationMs,
                                          hasAudio: item.audioFile != nil, seek: seek,
                                          change: change, show: { dialog = $0 }, report: { error = $0 })
                            } else {
                                let row = doc.cues[i]
                                let reading = TranscriptParagraphRow(paragraph: .init(cues: doc.cues[i...i], text: row.text),
                                    speakers: doc.speakers, hasAudio: item.audioFile != nil, seek: seek)
                                if editing {
                                    // Text selection has its own AppKit hit testing. Make
                                    // the entire inactive row a real action in edit mode.
                                    Button { activate(i) } label: {
                                        reading.allowsHitTesting(false).contentShape(Rectangle())
                                    }.buttonStyle(.plain).accessibilityLabel("Изменить реплику \(i + 1)")
                                } else {
                                    reading.contentShape(Rectangle()).contextMenu {
                                        Button("Изменить реплику") { activate(i) }
                                        Button("Копировать текст реплики") {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(row.text, forType: .string)
                                        }
                                    }
                                }
                            }
                            Divider().padding(.horizontal, 19).opacity(0.75)
                        }
                        .background(playing == i ? accent.opacity(0.12) : Color.clear)
                        .overlay(alignment: .leading) {
                            if playing == i { accent.frame(width: 3).allowsHitTesting(false) }
                        }
                        .id(i)
                    }
                }
            }
            .onChange(of: query) {
                if let first = visible.first { scroll.scrollTo(first, anchor: .top) }
            }
            .onChange(of: active) {
                if let active { scroll.scrollTo(active) }
            }
        }
        .background(TranscriptShortcuts(find: renaming ? nil : openSearch,
                                        undo: undo.isEmpty || searchFocus || renaming ? nil : undoEdit))
        // На каждом тике работаем с уже собранными репликами. Меняем
        // только индекс подсветки, не трогая фокус редактора и прокрутку.
        .onReceive(model.$position.combineLatest(model.$playing)) { time, running in
            playing = doc.cues.playingIndex(at: running ? time : nil)
        }
        .onChange(of: doc) {
            // После слияния или удаления реплики прежний индекс устаревает.
            playing = doc.cues.playingIndex(at: model.playing ? model.position : nil)
            // An undo snapshot before a pull could otherwise revert somebody
            // else's change. Keep the stack only across our own edits/echoes.
            if !doc.matches(lastChange) && !doc.matches(lastChange?.submitted) {
                undo.removeAll()
                typingAt = nil
            }
            if dialog != nil { closeStaleDialog() }
            if let active, !doc.cues.indices.contains(active) { self.active = nil }
        }
        .onDisappear { model.flushTyping() }
        .onChange(of: item.links[owner]?.documentVersion) {
            // A normal acknowledgement advances the version without changing
            // the displayed rows. Only the remote side of a conflict becomes
            // stale in that case, so leave unrelated dialogs open.
            if case .compare(.conflict, _, _) = dialog { closeStaleDialog() }
        }
        .sheet(item: $dialog) { request in
            TranscriptSheet(request: request, doc: doc, index: active) { next, choice in
                guard model.sameRevision(item, key: owner, snapshot: doc) else {
                    error = "Запись изменилась. Откройте сравнение заново."
                    dialog = nil
                    return
                }
                if let choice { resolve(choice, current: doc, result: next) }
                else { change(next, nil) }
                dialog = nil
            }
        }
    }

    private func heading(_ doc: Transcript) -> some View {
        HStack(spacing: 5) {
            Text("Расшифровка").audioFont(.section, weight: .semibold).accessibilityAddTraits(.isHeader)
            Text("· Реплик: \(doc.cues.count)").audioFont(.callout).foregroundStyle(secondary)
        }.fixedSize()
    }

    @ViewBuilder private func controls(_ doc: Transcript) -> some View {
        Button(action: openSearch) { Image(systemName: "magnifyingglass") }
            .buttonStyle(ActionButtonStyle(.icon)).accessibilityLabel("Поиск")
            .help("Найти в расшифровке (⌘F)")
        if editing || !undo.isEmpty {
            Button(action: undoEdit) { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(ActionButtonStyle(.icon)).accessibilityLabel("Отменить")
                .disabled(undo.isEmpty || searchFocus).help("Отменить правку (⌘Z)")
        }
        Button(editing ? "Готово" : "Изменить") {
            if editing {
                if let empty = doc.emptyIndex { closeSearch(); activate(empty); return }
                editing = false
                active = nil
                typingAt = nil
                error = nil
                model.flushTyping()
            } else {
                // Do not scroll to the first row if the reader was in the
                // middle of a long transcript. Clicking a row opens it in place.
                editing = true
                closeSearch()
            }
        }.buttonStyle(ActionButtonStyle(editing ? .primary : .secondary))
        exportMenu(doc, item: item)
        moreActions(doc)
    }

    @ViewBuilder private func moreActions(_ doc: Transcript) -> some View {
        // У расшифровки с одним говорящим и без истории переход в кабинет
        // мог быть единственным пунктом. Не оставляем пустое меню «…».
        let canMerge = doc.speakers.count > 1
        let original = history.original ?? (owner.isEmpty ? item.deviceText?.editable : nil)
        let canFetch = item.links[owner].map { ($0.documentVersion ?? $0.version) > 0 } ?? false
        let previous = history.reviewedLegacy == false ? nil : history.previous
        if canMerge || original != nil || canFetch || previous != nil {
            Menu {
                if canMerge {
                    Button("Объединить говорящих…") { dialog = .merge }
                }
                if let original {
                    Button("Вернуть исходную расшифровку…") {
                        dialog = .compare(.original, original.withCabinetVersion(1), nil)
                    }.disabled(doc.matches(original))
                } else if canFetch {
                    Button("Загрузить исходную расшифровку…") {
                        Task {
                            if let original = await model.fetchOriginal(item, owner: owner) {
                                dialog = .compare(.original, original, nil)
                            }
                        }
                    }
                }
                if let previous {
                    Button("Предыдущая версия…") { dialog = .compare(.previous, previous.withCabinetVersion(1), nil) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
             .help("Другие действия").accessibilityLabel("Другие действия")
        }
    }

    @ViewBuilder private func feedback(_ doc: Transcript) -> some View {
        if let empty = doc.emptyIndex {
            Button("Заполните реплику \(empty + 1), чтобы синхронизировать текст") {
                closeSearch(); activate(empty)
            }.buttonStyle(.plain).foregroundStyle(accent)
        } else if let error {
            Text(error).foregroundStyle(accent).audioFont(.caption)
        }
        if history.conflict == true, let remote {
            compareButton("Сравнить версии расшифровки", .conflict, remote, history.disputed)
        } else if let preview = history.preview {
            compareButton("Новая расшифровка готова", .preview, preview.withCabinetVersion(1), nil)
        } else if let legacy = item.legacyAlternative(owner) {
            compareButton("На Mac сохранился другой текст", .legacy, legacy, nil)
        } else if editing && active == nil {
            Text("Нажмите на реплику, чтобы изменить её").audioFont(.caption).foregroundStyle(secondary)
        } else if item.pendingEdits?[owner]?.document != nil {
            Text(model.automaticSyncEnabled ? "Сохранено на Mac · Ожидает синхронизации" : "Сохранено на Mac")
                .audioFont(.caption).foregroundStyle(secondary)
        }
    }

    private func compareButton(_ title: String, _ mode: ComparisonKind, _ other: Transcript, _ disputed: [Int]?) -> some View {
        HStack {
            Text(title).audioFont(.callout)
            Spacer()
            Button("Сравнить") { dialog = .compare(mode, other, disputed) }
                .buttonStyle(ActionButtonStyle(.secondary))
        }.padding(9).background(selection, in: RoundedRectangle(cornerRadius: 9))
    }

    private func closeStaleDialog() {
        dialog = nil
        error = "Расшифровка обновилась. Откройте действие заново."
    }

    private func openSearch() {
        searching = true
        searchFocus = true
    }

    private func undoEdit() {
        guard let before = undo.popLast() else { return }
        typingAt = nil
        lastChange = before
        error = nil
        model.editTranscript(item, key: owner, document: before)
    }

    private func closeSearch() {
        query = ""
        searchFocus = false
        searching = false
    }

    private func seek(_ position: Double) { model.seek(item, time: position, autoplay: true) }

    private func activate(_ index: Int) {
        typingAt = nil
        active = index
        editing = true
        error = nil
    }

    private func change(_ next: Transcript, _ typing: Int?) {
        let before = text.editable
        guard !next.matches(before) else { return }
        if typing == nil || typing != typingAt {
            undo.append(before)
        }
        typingAt = typing
        lastChange = next
        error = nil
        model.editTranscript(item, key: owner, document: next, typing: typing != nil)
    }

    private func resolve(_ kind: ComparisonKind, current: Transcript, result: Transcript) {
        var h = history
        if kind == .preview { h.preview = nil }
        if kind == .conflict { h.conflict = nil; h.disputed = nil }
        if kind == .legacy { h.reviewedLegacy = true }
        if !result.matches(current) { h.previous = current }
        if kind == .legacy && result.matches(current) { h.previous = item.legacyAlternative(owner) }
        undo.removeAll()
        typingAt = nil
        active = nil
        model.resolveTranscript(item, key: owner, current: current, result: result, history: h)
    }
}

private enum ComparisonKind: String {
    case preview = "Новая расшифровка"
    case original = "Исходная расшифровка"
    case previous = "Предыдущая версия"
    case conflict = "Версия из кабинета"
    case legacy = "Сохранённый текст на Mac"
}

private enum TranscriptDialog: Identifiable {
    case rename(String), merge, time(Int, Int)
    case compare(ComparisonKind, Transcript, [Int]?)
    var id: String {
        switch self {
        case .rename(let id): return "name-" + id
        case .merge: return "merge"
        case .time(let i, _): return "time-\(i)"
        case .compare(let mode, _, _): return mode.rawValue
        }
    }
}

private struct CueEditor: View {
    let doc: Transcript
    let index: Int
    let duration: Int
    let hasAudio: Bool
    let seek: (Double) -> Void
    let change: (Transcript, Int?) -> Void
    let show: (TranscriptDialog) -> Void
    let report: (String) -> Void
    // A server echo canonicalizes whitespace. Keep the live field's buffer
    // across that echo, including a space typed just before a pause. Otherwise
    // the next word can stick to the previous one when automatic sync is on.
    @State private var input: String?
    @State private var cursor: TextSelection?
    @State private var cut: Int?
    @FocusState private var focused: Bool

    private var row: Transcript.Cue { doc.cues[index] }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                if hasAudio {
                    Button(clockLabel(Double(row.start) / 1000)) { seek(Double(row.start) / 1000) }
                        .buttonStyle(ActionButtonStyle(.timestamp)).monospacedDigit()
                }
                Menu {
                    Button("Не определён") { assign(nil) }
                    ForEach(doc.speakers.keys.sorted(), id: \.self) { id in
                        Button(doc.speakers[id]!) { assign(id) }
                    }
                    Divider()
                    Button("Новый говорящий…") { show(.rename("")) }
                    if let id = row.speaker {
                        Button("Переименовать во всей записи…") { show(.rename(id)) }
                    }
                    if doc.speakers.count > 1 { Button("Объединить говорящих…") { show(.merge) } }
                } label: {
                    Text(row.speaker.flatMap { doc.speakers[$0] } ?? "Сменить говорящего").lineLimit(1)
                }.menuStyle(.borderlessButton).fixedSize().frame(maxWidth: 180, alignment: .leading).clipped()
                 .help("Сменить говорящего у этой реплики")
                Spacer(minLength: 0)
                Button { show(.time(index, duration)) } label: { Image(systemName: "clock") }
                    .buttonStyle(ActionButtonStyle(.icon)).accessibilityLabel("Изменить время").help("Изменить время реплики")
                Menu {
                    Button("Разделить здесь") {
                        let current = doc.replacing(index, with: .init(start: row.start, end: row.end,
                                                                       speaker: row.speaker, text: input ?? row.text))
                        do { change(try current.split(index, at: cut ?? 0), nil) }
                        catch { report(error.localizedDescription) }
                    }
                    if index + 1 < doc.cues.count {
                        Button("Объединить со следующей") { change(doc.joiningNext(index), nil) }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Действия с репликой")
            }
            TextField("Текст реплики", text: Binding(get: { input ?? row.text }, set: { value in
                input = value
                change(doc.replacing(index, with: .init(start: row.start, end: row.end, speaker: row.speaker, text: value)), index)
            }), selection: $cursor, axis: .vertical)
            .textFieldStyle(.plain).audioFont(.body).focused($focused)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { focused = true }
            .onChange(of: row.text) {
                if let input, row.text != input && row.text != Transcript.clean(input) {
                    self.input = nil
                    cut = nil
                }
            }
            .onChange(of: cursor) {
                // Opening an AppKit menu can clear selection. Remember the
                // last insertion point as a grapheme offset (including emoji).
                let value = input ?? row.text
                if case .selection(let range) = cursor?.indices,
                   let pos = range.lowerBound.samePosition(in: value) {
                    cut = value.distance(from: value.startIndex, to: pos)
                }
            }
        }
        .padding(11).background(panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(accent.opacity(0.6)))
        .padding(.horizontal, 12).padding(.vertical, 5)
    }

    private func assign(_ id: String?) {
        change(doc.replacing(index, with: .init(start: row.start, end: row.end, speaker: id, text: row.text)), nil)
    }
}

// Secondary operations are deliberately kept out of the reading surface.
// A conflict offers individual rows only when the model has verified their
// correspondence. Other comparisons preserve both complete documents.
private struct TranscriptSheet: View {
    let request: TranscriptDialog
    let doc: Transcript
    let index: Int?
    let apply: (Transcript, ComparisonKind?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var start = ""
    @State private var end = ""
    @State private var target = ""
    @State private var sources = Set<String>()
    @State private var error: String?
    @State private var selected = Set<Int>()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch request {
            case .rename(let id):
                Text(id.isEmpty ? "Новый говорящий" : "Переименовать во всей записи").font(.headline)
                TextField("Имя", text: $name).onAppear { name = doc.speakers[id] ?? "" }
                actions("Применить") {
                    let cleaned = Transcript.clean(name)
                    guard !cleaned.isEmpty && cleaned.count <= 100 else {
                        error = "Введите имя длиной от 1 до 100 символов."; return
                    }
                    var names = doc.speakers
                    if id.isEmpty {
                        guard let index, names.count < 40 else { error = "В записи уже 40 говорящих."; return }
                        let key = String(UUID().uuidString.prefix(24))
                        names[key] = cleaned
                        let row = doc.cues[index]
                        apply(Transcript(speakers: names, cues: doc.cues).replacing(index,
                            with: .init(start: row.start, end: row.end, speaker: key, text: row.text)), nil)
                    } else {
                        names[id] = cleaned
                        apply(Transcript(speakers: names, cues: doc.cues).withCabinetVersion(1), nil)
                    }
                }
            case .time(let i, let duration):
                Text("Время реплики").font(.headline)
                HStack {
                    VStack(alignment: .leading) { Text("Начало"); TextField("00:00:00.000", text: $start) }
                    VStack(alignment: .leading) { Text("Конец"); TextField("00:00:00.000", text: $end) }
                }.monospacedDigit().onAppear {
                    start = Transcript.timestamp(doc.cues[i].start)
                    end = Transcript.timestamp(doc.cues[i].end)
                }
                actions("Применить") {
                    do { apply(try doc.retimed(i, from: start, to: end, duration: duration), nil) }
                    catch { self.error = error.localizedDescription }
                }
            case .merge:
                Text("Объединить говорящих").font(.headline)
                let keys = doc.speakers.keys.sorted()
                Picker("Оставить имя", selection: $target) {
                    ForEach(keys, id: \.self) { id in Text(doc.speakers[id]!).tag(id) }
                }.onAppear { target = keys.first ?? "" }
                .onChange(of: target) { sources.remove(target) }
                Text("Перенести реплики от").foregroundStyle(secondary)
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(keys.filter { $0 != target }, id: \.self) { id in
                            Toggle(doc.speakers[id]!, isOn: Binding(get: { sources.contains(id) }, set: { value in
                                if value { sources.insert(id) } else { sources.remove(id) }
                            }))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: min(200, CGFloat(keys.count) * 28))
                let count = doc.cues.filter { sources.contains($0.speaker ?? "") }.count
                Text("Затронуто реплик – \(count)").foregroundStyle(secondary)
                actions("Объединить", disabled: sources.isEmpty || target.isEmpty) {
                    apply(doc.mergingSpeakers(sources, into: target), nil)
                }
            case .compare(let mode, let other, let conflicts):
                comparison(mode, other: other, conflicts: conflicts)
            }
            if let error { Text(error).foregroundStyle(accent) }
        }.padding(22).frame(width: width)
    }

    private var width: CGFloat {
        if case .compare = request { return 710 }
        return 400
    }

    private func actions(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        HStack {
            Spacer()
            Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
            Button(title, action: action).keyboardShortcut(.defaultAction).disabled(disabled)
        }
    }

    @ViewBuilder private func comparison(_ mode: ComparisonKind, other: Transcript, conflicts: [Int]?) -> some View {
        Text(mode == .conflict ? "Сравнение расшифровок" : mode.rawValue).font(.title3.bold())
        if let conflicts {
            Text("Отметьте реплики, которые хотите взять из кабинета. Остальные правки уже объединены.")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(conflicts, id: \.self) { i in
                        Toggle("Взять версию из кабинета", isOn: Binding(
                            get: { selected.contains(i) }, set: { value in
                                if value { selected.insert(i) } else { selected.remove(i) }
                            }))
                        HStack(alignment: .top) {
                            cue(doc, i).padding(9).background(selected.contains(i) ? panel : selection)
                            cue(other, i).padding(9).background(selected.contains(i) ? selection : panel)
                        }
                    }
                }
            }.frame(maxHeight: 340)
            actions("Применить выбор") {
                var rows = doc.cues
                for i in selected { rows[i] = other.cues[i] }
                apply(Transcript(speakers: doc.speakers, cues: rows).withCabinetVersion(1), mode)
            }
        } else {
            HStack(alignment: .top, spacing: 18) {
                column("Текущая расшифровка", doc)
                column(mode.rawValue, other)
            }.frame(height: 340)
            HStack {
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if mode == .conflict || mode == .preview || mode == .legacy {
                    Button("Оставить текущую") { apply(doc, mode) }
                }
                Button("Использовать эту версию") { apply(other, mode) }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func column(_ title: String, _ text: Transcript) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline)
                Text("· Реплик: \(text.cues.count)").foregroundStyle(secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(text.cues.indices, id: \.self) { i in cue(text, i) }
                }
            }.padding(10).background(panel, in: RoundedRectangle(cornerRadius: 9))
        }.frame(maxWidth: .infinity)
    }

    private func cue(_ text: Transcript, _ index: Int) -> some View {
        let row = text.cues[index]
        return VStack(alignment: .leading, spacing: 5) {
            Text("\(Transcript.timestamp(row.start)) – \(Transcript.timestamp(row.end))").monospacedDigit().foregroundStyle(secondary)
            if let id = row.speaker, let name = text.speakers[id] { Text(name).bold() }
            Text(row.text).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

// The library runs in an AppKit window without SwiftUI's scene commands.
// Handle shortcuts in this window's responder tree, never globally or over
// a sheet, the settings page or a separate title editor.
private struct TranscriptShortcuts: NSViewRepresentable {
    let find: (() -> Void)?
    let undo: (() -> Void)?

    class Keys: NSView {
        var find: (() -> Void)?
        var undo: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            // SwiftUI's multiline AppKit field consumes key equivalents before
            // sibling views. Scope this local monitor to its own library window.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      window.attachedSheet == nil,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
                else { return event }
                switch event.keyCode {
                case 3 where self.find != nil: self.find?(); return nil
                case 6 where self.undo != nil: self.undo?(); return nil
                default: return event
                }
            }
        }
    }

    func makeNSView(context: Context) -> Keys { Keys() }

    func updateNSView(_ view: Keys, context: Context) {
        view.find = context.environment.isEnabled ? find : nil
        view.undo = context.environment.isEnabled ? undo : nil
    }
}
