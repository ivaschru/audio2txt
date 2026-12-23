import AppKit
import SwiftUI
import XCTest
@testable import Audio2TXT

// Настоящие окна и обработчики получают события только внутри тестового
// процесса. Ни микрофон, ни библиотека пользователя для проверки не нужны.
@MainActor
final class RecordingPanelTests: XCTestCase {
    private func mouse(_ type: NSEvent.EventType, in window: NSWindow, at point: NSPoint) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        window.sendEvent(event)
    }

    private func click(in window: NSWindow, at point: NSPoint) throws {
        try mouse(.leftMouseDown, in: window, at: point)
        try mouse(.leftMouseUp, in: window, at: point)
    }

    func testRecordingDragAndRestore() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let suite = "Audio2TXT.panels." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Уже выбранное место диктовки должно пережить обновление клиента
        // и перенос панели записи на том же экране.
        let old = FloatingPanelPosition(displayID: screen.panelDisplayID, trailing: 80, top: 85)
        defaults.set(try JSONEncoder().encode(old), forKey: "dictationBadgePosition")
        let card = CaptureCard(scale: .standard, levels: MeterReading(), saving: false,
                               percent: nil, elapsed: { _ in 38_888 }, hide: {}, stop: {})
        func makePanel(_ kind: FloatingPanel.Kind) -> FloatingPanel {
            let panel = FloatingPanel(kind, defaults: defaults)
            panel.contentView = PanelHostingView(rootView: card)
            panel.fit(on: screen)
            panel.contentView?.layoutSubtreeIfNeeded()
            return panel
        }
        let panel = makePanel(.recording)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertEqual(panel.frame.origin, FloatingPanelPosition.defaultPosition.origin(
            for: panel.frame.size, in: screen.visibleFrame))
        let initial = panel.frame
        // Таймер и обе шкалы доступны для перетаскивания. Координаты mouseUp
        // уже относятся к переместившемуся окну.
        for y in [initial.height - 26, 44, 16] {
            let start = NSPoint(x: 60, y: y)
            try mouse(.leftMouseDown, in: panel, at: start)
            try mouse(.leftMouseDragged, in: panel, at: NSPoint(x: 30, y: y - 20))
            XCTAssertTrue(panel.isDraggingPanel)
            try mouse(.leftMouseUp, in: panel, at: start)
            XCTAssertFalse(panel.isDraggingPanel)
        }
        let moved = initial.offsetBy(dx: -90, dy: -60)
        XCTAssertEqual(panel.frame, moved)
        panel.orderOut(nil)
        panel.setFrameOrigin(.zero)
        panel.fit(on: screen)
        XCTAssertEqual(panel.frame, moved)
        XCTAssertEqual(makePanel(.recording).frame, moved)
        XCTAssertEqual(makePanel(.dictation).frame.origin, old.origin(for: initial.size, in: screen.visibleFrame))

        // Временное отсутствие внешнего дисплея не должно затереть координаты
        // на нём. В частности, обычный клик по таймеру не сохраняет позицию.
        let away = FloatingPanelPosition(displayID: "unplugged", trailing: 600, top: 550)
        let encoded = try JSONEncoder().encode(away)
        defaults.set(encoded, forKey: FloatingPanel.Kind.recording.rawValue)
        let fallback = makePanel(.recording)
        XCTAssertEqual(fallback.frame, initial)
        try click(in: fallback, at: NSPoint(x: 53, y: initial.height - 24))
        XCTAssertEqual(defaults.data(forKey: FloatingPanel.Kind.recording.rawValue), encoded)
    }

    func testCaptureButtonsAndBar() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let suite = "Audio2TXT.controls." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let panel = FloatingPanel(.recording, defaults: defaults)
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 820, height: 62),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        defer { window.orderOut(nil); panel.orderOut(nil) }
        for scale in AudioTextScale.allCases {
            var actions: [String] = []
            let card = CaptureCard(scale: scale, levels: MeterReading(), saving: false,
                                   percent: nil, elapsed: { _ in 38_888 },
                                   hide: { actions.append("hide") }, stop: { actions.append("stop") })
            panel.contentView = PanelHostingView(rootView: card)
            panel.fit(on: screen)
            panel.orderFront(nil)
            panel.contentView?.layoutSubtreeIfNeeded()
            let initial = panel.frame
            let y = initial.height - 11 - scale.size(34) / 2
            let hide = NSPoint(x: initial.width - 125, y: y)
            let stop = NSPoint(x: initial.width - 46, y: y)
            XCTAssertTrue(panel.isAction(at: hide))
            XCTAssertTrue(panel.isAction(at: stop))
            try click(in: panel, at: hide)
            try click(in: panel, at: stop)
            XCTAssertEqual(actions, ["hide", "stop"], "\(scale)")
            XCTAssertEqual(panel.frame, initial)

            // После остановки «Скрыть» сдвигается на бывшее место «Стоп».
            // Предыдущая область больше не должна блокировать перетаскивание.
            let savingCard = CaptureCard(scale: scale, levels: MeterReading(), saving: true,
                                         percent: 47, elapsed: { _ in 38_888 },
                                         hide: { actions.append("hide") }, stop: { XCTFail("Повторная остановка") })
            let host = try XCTUnwrap(panel.contentView as? PanelHostingView<CaptureCard>)
            host.rootView = savingCard
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(panel.isAction(at: hide))
            try click(in: panel, at: stop)
            XCTAssertEqual(actions.last, "hide")
            XCTAssertEqual(panel.frame, initial)

            // Даже при максимальном шрифте и длительности больше десяти
            // часов обе команды помещаются при минимальной ширине библиотеки.
            for shown in [false, true] {
                actions = []
                let bar = RecordingBar(panelVisible: shown, saving: false, percent: nil, elapsed: { _ in 38_888 },
                                       togglePanel: { actions.append("toggle") }, stop: { actions.append("stop") })
                    .environment(\.audioTextScale, scale)
                let barHost = PanelHostingView(rootView: bar)
                window.contentView = barHost
                window.setContentSize(NSSize(width: 820, height: barHost.fittingSize.height))
                window.orderFront(nil)
                barHost.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(barHost.fittingSize.width, 820)
                try click(in: window, at: NSPoint(x: 650, y: window.frame.height / 2))
                try click(in: window, at: NSPoint(x: 760, y: window.frame.height / 2))
                XCTAssertEqual(actions, ["toggle", "stop"], "\(scale), \(shown)")
            }
        }
        XCTAssertNil(defaults.data(forKey: FloatingPanel.Kind.recording.rawValue))
    }

    func testDictationRecoveryClicks() throws {
        _ = NSApplication.shared
        let panel = FloatingPanel(.dictation)
        defer { panel.orderOut(nil) }
        for scale in AudioTextScale.allCases {
            var actions: [String] = []
            let badge = DictationBadge(phase: .idle, feedback: Dictation.insertionFailureMessage,
                                       scale: scale, recovery: .init(copy: { actions.append("copy") },
                                                                    dismiss: { actions.append("dismiss") }))
            panel.contentView = PanelHostingView(rootView: badge)
            panel.fit(on: NSScreen.screens.first)
            panel.orderFront(nil)
            panel.contentView?.layoutSubtreeIfNeeded()
            XCTAssertFalse(panel.isAction(at: NSPoint(x: 50, y: panel.frame.height - 12)))
            try click(in: panel, at: NSPoint(x: 50, y: 23))
            try click(in: panel, at: NSPoint(x: panel.frame.width - 27, y: 23))
            XCTAssertEqual(actions, ["copy", "dismiss"], "\(scale)")
        }
    }
}
