import AppKit

/// Keeps LipSync within reach while the pill is hidden. The menu doesn't
/// activate the app, so a reading started here types into the focused field.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let item: NSStatusItem
    let menu = NSMenu()
    private let source: any IndicatorSource
    private weak var indicator: FloatingIndicator?
    private let toggle: () -> Void
    private let open: () -> Void
    private let name: String

    init(source: any IndicatorSource, indicator: FloatingIndicator, name: String,
         toggle: @escaping () -> Void, open: @escaping () -> Void) {
        self.source = source
        self.indicator = indicator
        self.name = name
        self.toggle = toggle
        self.open = open
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        item.button?.image = Self.icon(name)
        item.button?.toolTip = name
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
    }

    func remove() { NSStatusBar.system.removeStatusItem(item) }

    /// The pill in miniature.
    static func icon(_ name: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let outline = NSBezierPath(roundedRect: NSRect(x: 1.25, y: 4.75, width: 15.5, height: 8.5),
                                       xRadius: 4.25, yRadius: 4.25)
            outline.lineWidth = 1.5
            outline.stroke()
            NSBezierPath(roundedRect: NSRect(x: 6, y: 8.25, width: 6, height: 1.5), xRadius: 0.75, yRadius: 0.75).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = name
        return image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let session = source.reading
        add(source.status, nil)
        menu.addItem(.separator())
        switch session.phase {
        case .recording:
            add("Stop Reading", session.indicatorStarted ? #selector(toggleReading) : nil)
        case .finishing, .decoding:
            add("Stop Reading", nil)
        default:
            add("Start Reading", session.canStart ? #selector(toggleReading) : nil)
        }
        if session.canDiscard { add("Discard Reading", #selector(discard)) }
        menu.addItem(.separator())
        add("Open \(name)", #selector(openViewer))
        if indicator?.hasCustomPosition == true { add("Reset Pill Position", #selector(resetPosition)) }
        menu.addItem(.separator())
        add("Quit \(name)", #selector(quit), key: "q")
    }

    private func add(_ title: String, _ action: Selector?, key: String = "") {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.target = self
        entry.isEnabled = action != nil
        menu.addItem(entry)
    }

    func menuWillOpen(_ menu: NSMenu) {
        let session = source.reading
        guard session.phase == .recording, session.indicatorStarted else { return CursorInsertion.forgetMenuClicks() }
        let pointer = NSEvent.mouseLocation
        CursorInsertion.menuOpened(inMenuBar: NSScreen.screens.contains {
            $0.frame.insetBy(dx: -1, dy: -1).contains(pointer) && pointer.y >= $0.frame.maxY - 60
        })
    }

    func menuDidClose(_ menu: NSMenu) { CursorInsertion.menuClosed() }

    @objc private func toggleReading() {
        let session = source.reading
        // The state may have changed while the menu was open.
        if session.canStart {
            CursorInsertion.forgetMenuClicks()
            toggle()
        } else if session.phase == .recording && session.indicatorStarted {
            // Otherwise these clicks would keep the text out of the editor.
            CursorInsertion.excludeMenuClicks()
            toggle()
        }
    }
    @objc private func discard() { source.reading.discardReading() }
    @objc private func openViewer() { open() }
    @objc private func resetPosition() { indicator?.resetPosition() }
    @objc private func quit() { NSApp.terminate(nil) }
}
