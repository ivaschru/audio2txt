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
