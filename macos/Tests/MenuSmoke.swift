import AppKit
import SwiftUI

// Compile the actual NSViewRepresentable used by the app. A tiny test window
// exercises SwiftUI updates without loading the local library or requesting TCC.
@main
struct MenuSmoke {
    struct TestView: View {
        let title: String
        let enabled: Bool
        var body: some View {
            NativeActionMenu(title: title, items: Button(title) {})
                .disabled(!enabled)
        }
    }

    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                // Exercise AppKit in the existing GUI smoke host. Returning
                // to accessory mode must not prevent a subsequent reopen.
                for open in [true, true, false, true, false] {
                    ApplicationMenu.setLibraryOpen(open)
                    precondition(app.activationPolicy() == (open ? .regular : .accessory))
                }
                try checkStatusMenuSpaces()
                try await run()
                try await checkRowMenus()
                try await checkAppShortcuts()
                try await checkRenameField()
                try await checkRenameCancellation()
                try await checkAddedRecording()
                print("Native menu smoke passed.")
                exit(0)
            } catch {
                fputs(error.localizedDescription + "\n", stderr)
                exit(1)
            }
        }
        app.run()
    }

    // Имитируем два пространства без управления Mission Control на машине CI.
    // Рамка меню и принадлежность окон к столу заданы тестом. Поиск окна,
    // прикрепление к панели и снятие связи выполняет настоящий AppKit.
    private final class TestMenu: NSMenu {
        var menuFrame: NSRect = .zero
        override func accessibilityFrame() -> NSRect { menuFrame }
    }

    private final class TestPopup: NSPanel {
        var onCurrentDesktop = true
        override var isOnActiveSpace: Bool { onCurrentDesktop }
    }

    @MainActor
    private static func checkStatusMenuSpaces() throws {
        func popup(at x: CGFloat) -> TestPopup {
            let window = TestPopup(contentRect: NSRect(x: x, y: 100, width: 160, height: 80),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.level = .popUpMenu
            window.ignoresMouseEvents = true
            window.backgroundColor = .clear
            window.isOpaque = false
            window.orderFrontRegardless()
            return window
        }
        let menu = TestMenu(title: "Меню в строке состояния")
        let root = popup(at: 40)
        let contents = popup(at: 50)
        let other = popup(at: 300)
        root.addChildWindow(contents, ordered: .above)
        defer {
            root.removeChildWindow(contents)
            for window in [root, contents, other] { window.orderOut(nil) }
        }
        menu.menuFrame = root.frame
        other.onCurrentDesktop = false
        let policy = NSApp.activationPolicy()

        // Проверяем нормальный показ, затем сбой с отдельным окном отрисовки
        // и случай, когда на другом столе оказалось само окно меню.
        for (menuHere, contentsHere) in [(true, true), (true, false), (false, false)] {
            root.onCurrentDesktop = menuHere
            contents.onCurrentDesktop = contentsHere
            let anchor = StatusMenuAnchor(menu: menu)
            RunLoop.main.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: 0.02))
            let panel = root.parent as? NSPanel
            if menuHere && contentsHere {
                guard panel == nil else { throw Failure("Видимое меню перепривязано к другой панели.") }
            } else {
                guard let panel, panel.isVisible, panel.ignoresMouseEvents,
                      panel.styleMask.contains(.nonactivatingPanel),
                      panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications])
                else { throw Failure("Меню осталось на другом рабочем столе.") }
            }
            anchor.close()
            guard root.parent == nil, contents.parent === root, other.parent == nil,
                  panel?.isVisible != true, NSApp.activationPolicy() == policy else {
                throw Failure("После закрытия меню изменились окна или видимость в Dock.")
            }
        }
    }

    @MainActor
    private static func run() async throws {
        let view = NSHostingView(rootView: TestView(title: "Первый пункт", enabled: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 110),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Audio2TXT menu smoke"
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        let first = try await requestMenu(in: view, title: "Первый пункт", enabled: true)
        view.rootView = TestView(title: "Новый пункт", enabled: false)
        let second = try await requestMenu(in: view, title: "Новый пункт", enabled: false)
        guard first !== second,
              !second.items.contains(where: { $0.title == "Первый пункт" }) else {
            throw Failure("Native menu kept a previous SwiftUI snapshot.")
        }
    }

    // В коротком поле видна вся высота шрифта даже при выделении текста
    // длиннее окна. Проверяем реальные размеры редактора, а не только
    // высоту внешней рамки, которая раньше скрывала нижние части букв.
    @MainActor
    private static func checkRenameField() async throws {
        let name = "Друзья_запись с длинным названием для проверки прокрутки"
        for scale in AudioTextScale.allCases {
            let field = RenameField(title: .constant(name), save: {}, cancel: {})
                .environment(\.audioTextScale, scale)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 4)
            let host = NSHostingView(rootView: field)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 80),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil) }

            host.layoutSubtreeIfNeeded()
            guard let editor = find(NSTextView.self, in: host), let layout = editor.layoutManager,
                  let container = editor.textContainer else { throw Failure("Поле названия не открыто.") }
            window.makeFirstResponder(editor)
            editor.selectAll(nil)
            layout.ensureLayout(for: container)
            let line = layout.usedRect(for: container)
            guard line.width > editor.visibleRect.width, editor.visibleRect.minX == 0,
                  editor.visibleRect.height >= line.height,
                  editor.font?.pointSize == scale.size(CGFloat(AudioTextRole.title.rawValue)) else {
                throw Failure("Положение или высота выделенного названия изменились при масштабе \(scale).")
            }
            editor.moveToEndOfDocument(nil)
            editor.insertText("_конец", replacementRange: editor.selectedRange())
            try await Task.sleep(for: .milliseconds(80))
            guard editor.visibleRect.minX > 0, editor.string.hasSuffix("_конец") else {
                throw Failure("При вводе поле не прокрутилось к концу названия.")
            }
        }
    }

    @MainActor
    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    @MainActor
    private static func checkAddedRecording() async throws {
        // Длинная библиотека в небольшом окне. В первой строке важна
        // видимость и заголовка, и нижней строки с длительностью.
        var ids = (0..<30).map { _ in UUID() }
        func list(addedID: UUID?, status: String = "") -> some View {
            let snapshot = ids
            return RecordingList(addedID: addedID) {
                ForEach(snapshot, id: \.self) { id in
                    Text("Длинное название записи\nиз файла\n58:55 " + (id == addedID ? status : ""))
                        .frame(height: 80)
                }
            }
        }
        let host = NSHostingView(rootView: list(addedID: nil))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 230),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        guard let table = find(NSTableView.self, in: host) else {
            throw Failure("Не найден список записей.")
        }
        // Сначала скрыта только часть верхней строки, затем пользователь
        // ушёл далеко вниз. В обоих случаях новая запись должна быть видна.
        for offsetBeforeImport in [CGFloat(40), CGFloat(800)] {
            table.scroll(NSPoint(x: 0, y: offsetBeforeImport))
            guard table.visibleRect.minY > 0 else { throw Failure("Список не прокрутился.") }
            let added = UUID()
            ids.insert(added, at: 0)
            host.rootView = list(addedID: added)
            // SwiftUI применяет изменения строк асинхронно. Ждём именно
            // новую строку, а не кадр, оставшийся от предыдущего списка.
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(25))
                if table.numberOfRows == ids.count && table.visibleRect.minY <= table.rect(ofRow: 0).minY { break }
            }
            let row = table.rect(ofRow: 0)
            guard table.numberOfRows == ids.count, table.visibleRect.minY <= row.minY,
                  row.maxY <= table.visibleRect.maxY else {
                throw Failure("После импорта часть записи за границей списка. \(row), \(table.visibleRect)")
            }

            // После импорта можно уйти к другой записи. Процент обработки
            // в новой строке не должен возвращать список наверх.
            table.scrollRowToVisible(12)
            let offset = table.visibleRect.minY
            host.rootView = list(addedID: added, status: "22%")
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            guard offset > 0, table.visibleRect.minY == offset else {
                throw Failure("Изменение статуса сбросило ручную прокрутку.")
            }
        }
    }

    @MainActor
    private static func checkRenameCancellation() async throws {
        let name = "Запись на iPhone"
        var cancelled = false
        func title(renaming: Bool) -> some View {
            RecordingTitle(title: name, renaming: renaming)
                .opacity(renaming ? 0 : 1)
                .disabled(renaming)
                .accessibilityHidden(renaming)
                .overlay {
                    if renaming {
                        RenameField(title: .constant(name), save: {}, cancel: { cancelled = true })
                    }
                }
                .foregroundStyle(.black)
                .frame(width: 320, height: 64)
                .background(.white)
        }
        let host = NSHostingView(rootView: title(renaming: false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 64),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        // Сбой воспроизводился при выделении текста до клика по карандашу.
        // Простое выделение в уже открытом поле ввода его не вызывало.
        host.layoutSubtreeIfNeeded()
        // В новых SDK SwiftUI создаёт AXStaticText без NSTextField.
        // Проверяем публичные признаки и реальное выделение, без привязки
        // к имени приватного класса, которым реализован Text.
        func selectableTitle(in view: NSView) -> NSView? {
            if let label = view as? NSTextField, label.isSelectable, label.stringValue == name { return label }
            if view.accessibilityRole() == .staticText, view.accessibilityValue() as? String == name,
               view.responds(to: #selector(NSText.selectAll(_:))) { return view }
            for child in view.subviews {
                if let label = selectableTitle(in: child) { return label }
            }
            return nil
        }
        guard let label = selectableTitle(in: host) else { throw Failure("Название нельзя выделить перед переименованием.") }
        if let field = label as? NSTextField {
            field.selectText(nil)
        } else {
            _ = label.perform(#selector(NSText.selectAll(_:)), with: nil)
            guard label.accessibilitySelectedText() == name else { throw Failure("Не выделился текст названия.") }
        }
        host.rootView = title(renaming: true)
        host.layoutSubtreeIfNeeded()
        guard let editor = find(NSTextView.self, in: host), window.makeFirstResponder(editor),
              let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                            isARepeat: false, keyCode: 53) else {
            throw Failure("Не удалось начать переименование.")
        }
        window.sendEvent(escape)
        guard cancelled else { throw Failure("Escape не отменил переименование.") }
        host.rootView = title(renaming: false)

        // При ошибке строка и размеры поля оставались верными. Проверяем
        // саму отрисовку на белом фоне без доступа к содержимому экрана.
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(25))
            guard selectableTitle(in: host) != nil,
                  let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: image)
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    if let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                       pixel.redComponent < 0.5 { return }
                }
            }
        }
        throw Failure("После Escape пропало исходное название.")
    }

    @MainActor
    private static func checkRowMenus() async throws {
        // Ask the actual row views for their menus without starting a
        // modal tracking loop or depending on the foreground application.
        let host = NSHostingView(rootView: List {
            ForEach(0..<2) { row in
                Button("Row \(row)") {}
                    .overlay { NativeRowMenu(items: Button("Command \(row)") {}) }
            }
        }.listStyle(.plain))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        func rows(in view: NSView) -> [RowMenuView] {
            if let row = view as? RowMenuView { return [row] }
            return view.subviews.flatMap { rows(in: $0) }
        }
        for _ in 0..<100 {
            let cards = rows(in: host).sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
            if cards.count == 2 && cards.allSatisfy({ !$0.bounds.isEmpty }) {
                for (index, card) in cards.enumerated() {
                    let rect = card.convert(card.bounds, to: nil)
                    func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
                        NSEvent.mouseEvent(with: type, location: NSPoint(x: rect.midX, y: rect.midY),
                                           modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 1, clickCount: 1, pressure: 1)!
                    }
                    precondition(!RowMenuView.handles(event(.leftMouseDown)))
                    for click in [event(.rightMouseDown), event(.leftMouseDown, .control)] {
                        precondition(RowMenuView.handles(click))
                        let menu = card.menu(for: click)
                        menu?.update()
                        precondition(menu?.items.map(\.title) == ["Command \(index)"])
                    }
                }
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure("Missing recording menu views.")
    }

    private final class PasteProbe: NSTextView {
        var pasteCount = 0

        override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(paste(_:)) { return true }
            return super.validateUserInterfaceItem(item)
        }

        override func paste(_ sender: Any?) {
            // Verify that AppKit routes the command without touching the
            // system clipboard on a developer Mac or the CI runner.
            pasteCount += 1
        }
    }

    private final class SettingsProbe: NSObject {
        private(set) var openCount = 0

        @objc func open(_ sender: Any?) { openCount += 1 }
    }

    @MainActor
    private static func checkAppShortcuts() async throws {
        let settings = SettingsProbe()
        let menu = ApplicationMenu.make(settingsTarget: settings, settingsAction: #selector(SettingsProbe.open(_:)))
        let previousMenu = NSApp.mainMenu
        NSApp.mainMenu = menu
        defer { NSApp.mainMenu = previousMenu }
        let frame = NSRect(x: 0, y: 0, width: 260, height: 110)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let editor = PasteProbe(frame: frame)
        window.contentView = editor
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<40 where NSApp.keyWindow !== window {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard NSApp.keyWindow === window, window.makeFirstResponder(editor),
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                           characters: "v", charactersIgnoringModifiers: "v", isARepeat: false,
                                           keyCode: 9),
              menu.performKeyEquivalent(with: event), editor.pasteCount == 1 else {
            throw Failure("Command-V did not reach the focused text editor.")
        }
        // Settings must open from a focused window, including when a text
        // editor owns the first responder. Drive the real application menu.
        guard let preferences = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                                 timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                 characters: ",", charactersIgnoringModifiers: ",",
                                                 isARepeat: false, keyCode: 43),
              menu.performKeyEquivalent(with: preferences), settings.openCount == 1 else {
            throw Failure("Command-comma did not open settings.")
        }
    }

    @MainActor
    private static func requestMenu(in view: NSView, title: String, enabled: Bool) async throws -> NSMenu {
        // Wait for the representable update, not a fixed rendering delay. The
        // disabled case also verifies state before trying the menu factory.
        for _ in 0..<100 {
            if let button = findButton(in: view), button.isEnabled == enabled,
               button.accessibilityLabel() == title, let menu = button.makeMenu?() {
                menu.update()
                if menu.items.contains(where: { $0.title == title }) { return menu }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure("Timed out waiting for the native menu action: \(title)")
    }

    @MainActor
    private static func findButton(in view: NSView) -> NativeMenuButton? {
        if let button = view as? NativeMenuButton { return button }
        return view.subviews.lazy.compactMap { findButton(in: $0) }.first
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
