import AppKit

@MainActor
enum ApplicationMenu {
    // The main window has a Dock tile for its whole open lifetime, even
    // when it is hidden. Recording panels stay in the original agent mode.
    static func setLibraryOpen(_ open: Bool) {
        let policy: NSApplication.ActivationPolicy = open ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    static func make(settingsTarget: AnyObject, settingsAction: Selector) -> NSMenu {
        // An app launched from the menu bar has no storyboard menu. Install the standard
        // AppKit key equivalents for when one of its windows has focus.
        // Perform Close targets the focused window through the responder
        // chain. Terminate goes through the delegate's recording guard.
        let menu = NSMenu()
        let application = NSMenuItem()
        let applicationMenu = NSMenu(title: "Audio2TXT")
        let settings = applicationMenu.addItem(withTitle: "Настройки…", action: settingsAction, keyEquivalent: ",")
        settings.target = settingsTarget
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(withTitle: "Закрыть Audio2TXT", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q")
        application.submenu = applicationMenu
        menu.addItem(application)

        let file = NSMenuItem()
        let fileMenu = NSMenu(title: "Файл")
        fileMenu.addItem(withTitle: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        file.submenu = fileMenu
        menu.addItem(file)

        // Leave targets unset so AppKit sends the edit action to the focused
        // field or its field editor and validates it for the current selection.
        let edit = NSMenuItem()
        let editMenu = NSMenu(title: "Правка")
        editMenu.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Выделить всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.submenu = editMenu
        menu.addItem(edit)
        return menu
    }
}

// Пока библиотека открыта, приложение остаётся в Dock (.regular). На macOS 27
// в этом режиме AppKit может оставить окно, которое рисует системное меню,
// на рабочем столе библиотеки. Значок и сами пункты при этом доступны в другом
// полноэкранном пространстве, но под значком ничего не видно.
@MainActor
final class StatusMenuAnchor {
    private let menu: NSMenu
    private var panel: NSPanel?

    init(menu: NSMenu) {
        self.menu = menu
        // В menuWillOpen окно ещё не размещено. Первый оборот цикла отслеживания
        // меню уже знает экран и окончательные координаты, включая второй монитор.
        // При быстром закрытии владелец отпускает объект и отложенная работа гаснет.
        RunLoop.main.perform(inModes: [.eventTracking]) { [weak self] in
            MainActor.assumeIsolated {
                self?.attach()
            }
        }
    }

    private func attach() {
        // accessibilityFrame читает геометрию собственного NSMenu без разрешения
        // на управление компьютером. По ней выбираем именно это всплывающее окно,
        // не затрагивая контекстные меню, подсказки и панели записи.
        let frame = menu.accessibilityFrame()
        guard let popup = NSApp.windows.first(where: {
            $0.level == .popUpMenu && $0.isVisible && $0.parent == nil && $0.frame == frame
        }) else { return }

        // AppKit может показывать содержимое в дочернем окне. Само меню тогда
        // числится на активном столе, хотя его видимая часть осталась на другом.
        guard !popup.isOnActiveSpace || popup.childWindows?.contains(where: { !$0.isOnActiveSpace }) == true
        else { return }

        // Дочерние окна перемещаются вместе с родителем. На время показа даём
        // меню прозрачную опору на всех столах, сохраняя системные нажатия,
        // навигацию и подсветку. Панель не забирает фокус у текущей программы.
        let panel = NSPanel(contentRect: NSRect(origin: frame.origin, size: NSSize(width: 1, height: 1)),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.orderFrontRegardless()
        panel.addChildWindow(popup, ordered: .above)
        self.panel = panel
    }

    func close() {
        // Вернуть окно AppKit до скрытия панели. При следующем открытии меню
        // может оказаться на другом экране или получить другой размер.
        guard let panel else { return }
        for child in panel.childWindows ?? [] { panel.removeChildWindow(child) }
        panel.orderOut(nil)
        self.panel = nil
    }
}
