import AppKit

@MainActor private final class Backend: UpdateBackend {
    var automaticallyChecks = false
    var canCheck = true
    var canPrepareAhead = false
    func start() throws {}
    func check() {}
    func checkInBackground() {}
    func newestBuild() async -> String? { nil }
}

@main struct StatusMenuCheck {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var info: [String: Any] = ["CFBundleShortVersionString": "1.0.4", "CFBundleVersion": "42"]
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var calls = [String]()
        var state = StatusMenuState.unpaired
        func make(_ backend: (any UpdateBackend)?) -> StatusMenuContent {
            let updater = AppUpdater(configuration: UpdateConfiguration(info: info), backend: backend)
            updater.start()
            return StatusMenuContent(name: "LipSync", icon: NSImage(size: NSSize(width: 32, height: 32)),
                                     updater: updater, pasteboard: board, state: { state },
                                     actions: .init(open: { calls.append("open") },
                                                    settings: { calls.append("settings") },
                                                    updates: { calls.append("updates") },
                                                    quit: { calls.append("quit") }))
        }

        let plain = make(nil)
        precondition(plain.menu.item(withTitle: "Check for Updates…")?.isEnabled == false)

        info["SUFeedURL"] = "https://example.com/appcast.xml"
        info["SUPublicEDKey"] = Data(repeating: 1, count: 32).base64EncodedString()
        let content = make(Backend())
        let menu = content.menu
        content.menuNeedsUpdate(menu)
        let titles = menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.title }
        precondition(titles == ["LipSync", "-", "LipSync 1.0.4", "-", "Check for Updates…", "Settings…", "-", "Quit LipSync"],
                     "\(titles)")
        precondition(menu.items.allSatisfy { $0.submenu == nil && ($0.isHidden || $0.isSeparatorItem || $0.isEnabled) })
        precondition(menu.item(withTitle: "Settings…")?.keyEquivalent == ",")
        precondition(menu.item(withTitle: "Quit LipSync")?.keyEquivalent == "q")

        // The header follows the connection and the menu's own highlight.
        precondition(content.header.accessibilityLabel() == "LipSync, Not paired")
        state = .connected
        content.menuNeedsUpdate(menu)
        precondition(content.header.accessibilityLabel() == "LipSync, Connected")
        content.menu(menu, willHighlight: menu.items[0])
        precondition(content.header.highlighted)
        content.menu(menu, willHighlight: menu.items[4])
        precondition(!content.header.highlighted)
        content.menu(menu, willHighlight: menu.items[0])
        content.menuDidClose(menu)
        precondition(!content.header.highlighted)

        func click(_ type: NSEvent.EventType, _ point: NSPoint) {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                           windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            if type == .leftMouseDown { content.header.mouseDown(with: event) } else { content.header.mouseUp(with: event) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        click(.leftMouseDown, NSPoint(x: 30, y: 20))
        click(.leftMouseUp, NSPoint(x: 30, y: 200))
        precondition(calls.isEmpty)
        click(.leftMouseDown, NSPoint(x: 30, y: 20))
        click(.leftMouseUp, NSPoint(x: 30, y: 20))
        precondition(calls == ["open"])
        precondition(content.header.accessibilityPerformPress())
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        for index in [0, 4, 5, 7] { menu.performActionForItem(at: index) }
        precondition(calls == ["open", "open", "open", "updates", "settings", "quit"], "\(calls)")

        content.version.button.performClick(nil)
        precondition(board.string(forType: .string) == "LipSync 1.0.4 (42)")
        precondition(content.version.button.accessibilityLabel() == "Copied")
        content.menuNeedsUpdate(menu)
        precondition(content.version.button.accessibilityLabel() == "Copy version")
        board.clearContents()
        menu.performActionForItem(at: 2)
        precondition(board.string(forType: .string) == "LipSync 1.0.4 (42)")

        // Return, Enter and Space reach the custom rows and nothing else.
        let keys = menu.items.filter(\.isHidden)
        precondition(keys.map(\.keyEquivalent) == ["\r", "\u{3}", " "])
        func press() {
            // As AppKit does: clear the highlight, close, then act.
            content.menu(menu, willHighlight: nil)
            content.menuDidClose(menu)
            for key in keys where key.isEnabled { menu.performActionForItem(at: menu.index(of: key)) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        calls = []
        board.clearContents()
        content.menuNeedsUpdate(menu)
        precondition(keys.allSatisfy { !$0.isEnabled && $0.allowsKeyEquivalentWhenHidden })
        content.menu(menu, willHighlight: menu.items[0])
        precondition(keys.allSatisfy(\.isEnabled))
        press()
        precondition(calls == ["open"], "\(calls)")
        content.menu(menu, willHighlight: menu.items[2])
        press()
        precondition(board.string(forType: .string) == "LipSync 1.0.4 (42)")
        content.menu(menu, willHighlight: menu.items[0])
        content.menu(menu, willHighlight: menu.items[5])
        precondition(keys.allSatisfy { !$0.isEnabled })
        content.menu(menu, willHighlight: menu.items[0])
        content.menu(menu, willHighlight: nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
        precondition(keys.allSatisfy { !$0.isEnabled })
        precondition(content.version.button.refusesFirstResponder)
        print("Menu bar menu checks passed")
    }
}
