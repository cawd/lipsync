import AppKit

/// Keeps LipSync within reach while the pill is hidden.
@MainActor
final class StatusMenu {
    private let item: NSStatusItem
    private let content: StatusMenuContent

    init(source: any IndicatorSource, name: String, updater: AppUpdater, actions: StatusMenuContent.Actions) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        content = StatusMenuContent(name: name, icon: NSApp.applicationIconImage, updater: updater,
                                    state: { source.menuState }, actions: actions)
        item.button?.image = Self.icon(name)
        item.button?.toolTip = name
        item.menu = content.menu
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
}

extension IndicatorSource {
    var menuState: StatusMenuState {
        switch reading.phase {
        case .ready, .recording, .finishing, .decoding: return .connected
        case .preparing, .connecting, .pairing: return .connecting
        case .off: break
        }
        if reading.reconnecting { return .connecting }
        return reading.remembersPhone ? .disconnected : .unpaired
    }
}
