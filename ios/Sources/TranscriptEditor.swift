import SwiftUI
import UIKit

// В истории хранятся уже видимые границы реплик. При чтении JSON признак
// ручной разбивки восстанавливается отдельно, как в редакторе macOS.
enum TranscriptMode: String, CaseIterable {
    case edit = "Изменить"
    case conflict = "Сравнить правки"
    case preview = "Новая расшифровка"
    case legacy = "Прежний текст с iPhone"
    case original = "Исходная расшифровка"
    case previous = "Предыдущая версия"

    func alternative(_ row: Recording, _ key: String) -> Transcript? {
        let history = row.history(key)
        switch self {
        case .edit: return nil
        case .conflict: return history.conflict == true ? row.cachedDocument(key)?.editable : nil
        case .preview: return history.preview?.withCabinetVersion(1)
        case .legacy: return row.legacyAlternative(key)
        case .original: return history.original?.withCabinetVersion(1)
        case .previous: return history.reviewedLegacy == false ? nil : history.previous?.withCabinetVersion(1)
        }
    }
}

// Один снимок на открытие экрана. На фоне может завершиться другая
// расшифровка или прийти новая версия с сайта. Не подменяем варианты
// под пальцем пользователя и проверяем их повторно при сохранении.
struct TranscriptSnapshot: Identifiable {
    let id: UUID
    let key: String
    let version: Int?
    let current: Transcript
    let mode: TranscriptMode
    let alternative: Transcript?
    let disputed: [Int]?
    let duration: Int

    init(_ row: Recording, key: String, current: Transcript, mode: TranscriptMode) {
        self.id = row.id
        self.key = key
        self.version = row.links[key]?.documentVersion
        self.current = current.editable
        self.mode = mode
        self.alternative = mode.alternative(row, key)
        self.disputed = row.history(key).disputed
        self.duration = Int((row.duration * 1000).rounded())
    }

    // Если изменилась структура, общий алгоритм не выдаёт индексов.
    // Тогда сравниваем два полных документа. При точном соответствии
    // интервалов заменяем только выбранные реплики и сохраняем остальные.
    func choosingRemote(_ selected: Set<Int>) -> Transcript {
        guard let alternative else { return current }
        guard mode == .conflict, let disputed else { return alternative }
        var cues = current.cues
        for i in disputed where selected.contains(i) { cues[i] = alternative.cues[i] }
        return Transcript(speakers: current.speakers, cues: cues).withCabinetVersion(1)
    }
}

extension Recording {
    mutating func acceptTranscript(_ snapshot: TranscriptSnapshot, result: Transcript) {
        let key = snapshot.key
        var history = history(key)
        if let legacy = legacyAlternative(key) {
            history.previous = legacy
            history.reviewedLegacy = false
        }
        switch snapshot.mode {
        case .preview: history.preview = nil
        case .conflict: history.conflict = nil; history.disputed = nil
        case .legacy: history.reviewedLegacy = true
        default: break
        }
        let changed = !snapshot.current.matches(result)
        if changed, history.reviewedLegacy != false { history.previous = snapshot.current }
        putHistory(history, key)
        if result.matches(cachedDocument(key)?.editable) {
            clearTextEdit(key)
        } else if changed || snapshot.mode == .conflict {
            writeText(result.withCabinetVersion(1), key: key)
        }
    }
}

struct TranscriptActions: View {
    let library: Library
    let item: Recording
    let transcript: Transcript
    @State private var sheet: TranscriptSnapshot?
    private var key: String { item.editorKey(library.account?.accountId) }

    var body: some View {
        let choices = TranscriptMode.allCases.filter { $0.alternative(item, key) != nil }
        VStack(alignment: .leading) {
            HStack {
                Button("Изменить", systemImage: "pencil") { show(.edit) }
                Spacer()
                if !choices.isEmpty {
                    Menu("Версии", systemImage: "clock.arrow.circlepath") {
                        ForEach(choices, id: \.self) { mode in
                            Button(mode.rawValue) { show(mode) }
                        }
                    }
                }
            }
            if let pending = choices.first, [.conflict, .preview, .legacy].contains(pending) {
                Button(pending.rawValue, systemImage: "doc.on.doc") { show(pending) }
            }
        }
        .buttonStyle(.borderless)
        .sheet(item: $sheet) { snapshot in
            TranscriptSheet(library: library, snapshot: snapshot)
        }
    }

    private func show(_ mode: TranscriptMode) {
        sheet = TranscriptSnapshot(item, key: key, current: transcript, mode: mode)
    }
}

private struct TranscriptSheet: View {
    let library: Library
    let snapshot: TranscriptSnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Transcript
    @State private var undo: [Transcript] = []
    @State private var selected = Set<Int>()
    @State private var other = true
    @State private var error: String?
    @State private var search = ""

    init(library: Library, snapshot: TranscriptSnapshot) {
        self.library = library
        self.snapshot = snapshot
        _draft = State(initialValue: snapshot.current)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let alternative = snapshot.alternative {
                    comparison(alternative)
                } else {
                    editor
                }
            }
            .navigationTitle(snapshot.mode == .edit ? "Правка расшифровки" : snapshot.mode.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } }
                if snapshot.mode == .edit {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Отменить правку", systemImage: "arrow.uturn.backward") {
                            if let previous = undo.popLast() { draft = previous }
                        }.disabled(undo.isEmpty)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Сохранить") { save(draft.submitted.withCabinetVersion(1)) }
                            .disabled(draft.matches(snapshot.current))
                    }
                }
            }
            .alert("Не удалось сохранить", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("ОК") { error = nil }
            } message: { Text(error ?? "") }
        }
        .interactiveDismissDisabled(!draft.matches(snapshot.current))
    }

    private var editor: some View {
        List {
            ForEach(draft.cues.indices, id: \.self) { i in
                let row = draft.cues[i]
                let name = row.speaker.flatMap { draft.speakers[$0] } ?? ""
                if search.isEmpty || name.localizedCaseInsensitiveContains(search) || row.text.localizedCaseInsensitiveContains(search) {
                    NavigationLink(value: i) { cue(draft, i) }
                }
            }
        }
        .searchable(text: $search, prompt: "Текст или говорящий")
        .navigationDestination(for: Int.self) { i in
            CueEditor(document: draft, index: i, duration: snapshot.duration) { edited in
                if !edited.matches(draft) {
                    undo.append(draft)
                    draft = edited
                }
            }
        }
    }

    @ViewBuilder private func comparison(_ alternative: Transcript) -> some View {
        if snapshot.mode == .conflict, let indices = snapshot.disputed {
            List {
                ForEach(indices, id: \.self) { i in
                    Section("Реплика \(i + 1)") {
                        option("На iPhone", snapshot.current, i, false)
                        option("В кабинете", alternative, i, true)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button("Применить выбранные варианты") { save(snapshot.choosingRemote(selected)) }
                    .buttonStyle(.borderedProminent).padding()
            }
        } else {
            let shown = other ? alternative : snapshot.current
            VStack {
                Picker("Версия", selection: $other) {
                    Text("Текущая").tag(false)
                    Text(snapshot.mode == .conflict ? "В кабинете" : "Для сравнения").tag(true)
                }.pickerStyle(.segmented).padding(.horizontal)
                List(shown.cues.indices, id: \.self) { i in cue(shown, i) }
                Button(other ? "Использовать эту версию" : "Оставить текущую") { save(shown) }
                    .buttonStyle(.borderedProminent).padding(.bottom)
            }
        }
    }

    private func option(_ label: String, _ text: Transcript, _ i: Int, _ remote: Bool) -> some View {
        let chosen = selected.contains(i) == remote
        return Button {
            if remote { selected.insert(i) } else { selected.remove(i) }
        } label: {
            VStack(alignment: .leading) {
                Label(label, systemImage: chosen ? "checkmark.circle.fill" : "circle")
                cue(text, i).foregroundStyle(.primary)
            }
        }.accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func cue(_ text: Transcript, _ i: Int) -> some View {
        let row = text.cues[i]
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let id = row.speaker { Text(text.speakers[id] ?? id).bold() }
                Text(Transcript.timestamp(row.start)).monospacedDigit()
            }.font(.footnote).foregroundStyle(.secondary)
            Text(row.text).textSelection(.enabled)
        }.padding(.vertical, 4)
    }

    private func save(_ result: Transcript) {
        do {
            try library.saveTranscript(snapshot, result: result)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private struct CueEditor: View {
    let document: Transcript
    let index: Int
    let duration: Int
    let apply: (Transcript) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var speaker: String
    @State private var name: String
    @State private var start: String
    @State private var end: String
    @State private var cursor = 0
    @State private var error: String?
    private static let newID = "+"

    init(document: Transcript, index: Int, duration: Int, apply: @escaping (Transcript) -> Void) {
        self.document = document
        self.index = index
        self.duration = duration
        self.apply = apply
        let row = document.cues[index]
        _text = State(initialValue: row.text)
        _speaker = State(initialValue: row.speaker ?? "")
        _name = State(initialValue: document.speakers[row.speaker ?? ""] ?? "")
        _start = State(initialValue: Transcript.timestamp(row.start))
        _end = State(initialValue: Transcript.timestamp(row.end))
    }

    var body: some View {
        Form {
            Section("Текст реплики") {
                CursorText(text: $text, cursor: $cursor).frame(minHeight: 132)
                Button("Разделить у курсора") { change { try $0.split(index, at: cursor) } }
                if index + 1 < document.cues.count {
                    Button("Объединить со следующей") { change { $0.joiningNext(index) } }
                }
            }
            Section {
                Picker("Говорящий", selection: $speaker) {
                    Text("Без метки").tag("")
                    ForEach(document.speakers.keys.sorted(), id: \.self) { id in
                        Text(document.speakers[id] ?? id).tag(id)
                    }
                    Text("Новый говорящий").tag(Self.newID)
                }.onChange(of: speaker) { _, id in name = document.speakers[id] ?? "" }
                if !speaker.isEmpty {
                    TextField("Имя", text: $name)
                    if speaker != Self.newID && document.speakers.count > 1 {
                        Menu("Объединить говорящего с…") {
                            ForEach(document.speakers.keys.sorted().filter { $0 != speaker }, id: \.self) { id in
                                Button(document.speakers[id] ?? id) {
                                    change { $0.mergingSpeakers([speaker], into: id) }
                                }
                            }
                        }
                    }
                }
            } footer: {
                Text("Выбор говорящего относится к этой реплике. Переименование и объединение действуют во всей записи.")
            }
            Section("Время") {
                LabeledContent("Начало") { TextField("Начало", text: $start) }
                LabeledContent("Конец") { TextField("Конец", text: $end) }
            }.monospacedDigit().multilineTextAlignment(.trailing)
        }
        .navigationTitle("Реплика \(index + 1)")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Готово") { change { $0 } } }
        }
        .alert("Проверьте реплику", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("ОК") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func change(_ transform: (Transcript) throws -> Transcript) {
        do {
            guard !Transcript.clean(text).isEmpty else { throw AppError.message("Введите текст реплики.") }
            var names = document.speakers
            var id: String? = speaker.isEmpty ? nil : speaker
            if !speaker.isEmpty {
                let clean = Transcript.clean(name)
                guard (1...100).contains(clean.count) else { throw AppError.message("Введите имя длиной от 1 до 100 символов.") }
                if speaker == Self.newID {
                    guard names.count < 40 else { throw AppError.message("В записи уже 40 говорящих.") }
                    id = String(UUID().uuidString.prefix(24))
                }
                if let id { names[id] = clean }
            }
            let row = document.cues[index]
            var next = Transcript(speakers: names, cues: document.cues).replacing(index,
                with: .init(start: row.start, end: row.end, speaker: id, text: text))
            // У старого импорта длительность могла быть округлена до секунды.
            // Не заставляем исправлять исходные интервалы ради опечатки.
            if start != Transcript.timestamp(row.start) || end != Transcript.timestamp(row.end) {
                next = try next.retimed(index, from: start, to: end, duration: duration)
            }
            apply(try transform(next))
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

// UITextView отдаёт положение курсора в UTF-16, а общий split работает
// с Character. Переводим позицию на границу символа до изменения текста,
// чтобы эмодзи и составные буквы не сдвигали место разреза.
private struct CursorText: UIViewRepresentable {
    @Binding var text: String
    @Binding var cursor: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.accessibilityLabel = "Текст реплики"
        view.text = text
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.input = self
        if view.text != text { view.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var input: CursorText
        init(_ input: CursorText) { self.input = input }
        func textViewDidChange(_ view: UITextView) {
            input.text = view.text
            textViewDidChangeSelection(view)
        }
        func textViewDidChangeSelection(_ view: UITextView) {
            let string = view.text ?? ""
            let prefix = NSRange(location: 0, length: view.selectedRange.location)
            if let range = Range(prefix, in: string) { input.cursor = string[range].count }
        }
    }
}
