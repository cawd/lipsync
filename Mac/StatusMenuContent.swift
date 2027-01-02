import AppKit

/// The connection line under the app's name in the menu bar menu.
enum StatusMenuState: Equatable {
    case connected, connecting, disconnected, unpaired

    var text: String {
        switch self {
        case .connected: "Connected"
        case .connecting: "Connecting"
        case .disconnected: "Disconnected"
        case .unpaired: "Not paired"
        }
    }
}

/// The contents of the menu bar menu, apart from the status item itself.
@MainActor
final class StatusMenuContent: NSObject, NSMenuDelegate {
    static let width: CGFloat = 240
    static let inset: CGFloat = 16

    @MainActor struct Actions {
        var open: () -> Void
        var settings: () -> Void
        var updates: () -> Void
        var quit: () -> Void = { NSApp.terminate(nil) }
    }

    let menu = NSMenu()
    let header: StatusMenuHeader
    let version: StatusMenuVersion
    private let updates: NSMenuItem
    private let state: () -> StatusMenuState
    private let updater: AppUpdater
    private let actions: Actions
    private var keys = [NSMenuItem]()
    /// The custom row that Return, Enter or Space chooses.
    private weak var chosen: NSView?
    private var release: Timer?

    init(name: String, icon: NSImage, updater: AppUpdater, pasteboard: NSPasteboard = .general,
         state: @escaping () -> StatusMenuState, actions: Actions) {
        self.state = state
        self.updater = updater
        self.actions = actions
        header = StatusMenuHeader(name: name, icon: icon)
        let configuration = updater.configuration
        version = StatusMenuVersion(name: name, version: configuration.version ?? configuration.build ?? "–",
                                    copy: configuration.versionLabel, pasteboard: pasteboard)
        updates = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        menu.minimumWidth = Self.width

        let top = add(name, #selector(open))
        top.view = header
        header.press = { [weak self] in self?.choose() }
        menu.addItem(.separator())
        // Enabled so VoiceOver reaches the copy button. Choosing it with
        // Return copies too.
        add("\(name) \(version.version)", #selector(copyVersion)).view = version
        menu.addItem(.separator())
        updates.target = self
        menu.addItem(updates)
        // AppKit would add an icon for a standard name such as openSettings.
        add("Settings…", #selector(showSettings), key: ",")
        menu.addItem(.separator())
        add("Quit \(name)", #selector(quitApp), key: "q")
        // AppKit doesn't choose items with a custom view from the keyboard,
        // so hidden items take Return, Enter and Space while one is highlighted.
        for key in ["\r", "\u{3}", " "] {
            let entry = add("", #selector(chooseWithKey), key: key)
            entry.keyEquivalentModifierMask = []
            entry.isHidden = true
            entry.allowsKeyEquivalentWhenHidden = true
            entry.isEnabled = false
            keys.append(entry)
        }
        refresh()
    }

    @discardableResult private func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.target = self
        menu.addItem(entry)
        return entry
    }

    func refresh() {
        header.state = state()
        updates.isEnabled = updater.isAvailable
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        version.reset()
        self.menu(menu, willHighlight: nil)
        offerKeys(to: nil)
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        header.highlighted = item?.view === header
        version.highlighted = item?.view === version
        if let item {
            offerKeys(to: item.view)
        } else if chosen != nil, release == nil {
            // AppKit clears the highlight just before it acts on a key.
            let timer = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.offerKeys(to: nil) }
            }
            RunLoop.main.add(timer, forMode: .common)
            release = timer
        }
    }

    func menuDidClose(_ menu: NSMenu) { self.menu(menu, willHighlight: nil) }

    private func offerKeys(to view: NSView?) {
        release?.invalidate()
        release = nil
        chosen = view
        for key in keys { key.isEnabled = view != nil }
    }

    @objc private func chooseWithKey() {
        let view = chosen
        offerKeys(to: nil)
        if view === header { choose() } else if view === version { copyVersion() }
    }

    /// A custom view receives its own clicks, so it closes the menu itself.
    private func choose() {
        menu.cancelTracking()
        // Let the menu finish closing before the window comes forward.
        perform(#selector(open), with: nil, afterDelay: 0, inModes: [.default])
    }

    @objc private func open() { actions.open() }
    @objc private func showSettings() { actions.settings() }
    @objc private func checkForUpdates() { actions.updates() }
    @objc private func copyVersion() { version.copyVersion() }
    @objc private func quitApp() { actions.quit() }
}

/// App icon, name and connection. The whole row opens the app.
final class StatusMenuHeader: NSView {
    var state = StatusMenuState.unpaired { didSet { if state != oldValue { update() } } }
    var highlighted = false { didSet { if highlighted != oldValue { update() } } }
    var press: () -> Void = {}

    private let selection = NSVisualEffectView()
    private let icon = NSImageView()
    private let title: NSTextField
    private let mark = NSImageView()
    private let status = NSTextField(labelWithString: "")
    private let name: String

    init(name: String, icon image: NSImage) {
        self.name = name
        title = NSTextField(labelWithString: name)
        super.init(frame: NSRect(x: 0, y: 0, width: StatusMenuContent.width, height: 52))
        autoresizingMask = .width

        selection.material = .selection
        selection.state = .active
        selection.isEmphasized = true
        selection.blendingMode = .withinWindow
        selection.frame = bounds.insetBy(dx: 5, dy: 0)
        selection.autoresizingMask = [.width, .height]
        let radius: CGFloat = if #available(macOS 26, *) { 8 } else { 4 }
        let mask = NSImage(size: NSSize(width: radius * 2 + 1, height: radius * 2 + 1), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        mask.resizingMode = .stretch
        selection.maskImage = mask
        addSubview(selection)

        // The system icon image carries transparent margins around its tile.
        let side: CGFloat = 32, full: CGFloat = 40
        icon.image = image
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.frame = NSRect(x: StatusMenuContent.inset - (full - side) / 2, y: (bounds.height - full) / 2,
                            width: full, height: full)
        addSubview(icon)

        let left = StatusMenuContent.inset + side + 10
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = NSRect(x: left - 2, y: 26, width: bounds.width - left - 14, height: 17)
        status.font = .systemFont(ofSize: 12)
        status.frame = NSRect(x: left + 11, y: 10, width: bounds.width - left - 27, height: 15)
        mark.frame = NSRect(x: left, y: 12.5, width: 10, height: 10)
        for label in [title, status] {
            label.lineBreakMode = .byTruncatingTail
            label.autoresizingMask = .width
        }
        for view in [title, mark, status] as [NSView] { addSubview(view) }
        for view in [icon, title, mark, status] as [NSView] { view.setAccessibilityElement(false) }
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityHelp("Opens \(name)")
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func update() {
        selection.isHidden = !highlighted
        title.textColor = highlighted ? .selectedMenuItemTextColor : .labelColor
        let quiet: NSColor = highlighted ? .selectedMenuItemTextColor.withAlphaComponent(0.85) : .secondaryLabelColor
        status.textColor = quiet
        status.stringValue = state.text
        let left = StatusMenuContent.inset + 42
        if state == .unpaired {
            mark.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            mark.contentTintColor = quiet
            mark.frame = NSRect(x: left - 1, y: 11.5, width: 13, height: 12)
            status.frame.origin.x = left + 14
        } else {
            let color: NSColor = switch state {
            case .connected: .systemGreen
            case .connecting: .systemOrange
            default: highlighted ? quiet : .tertiaryLabelColor
            }
            mark.image = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
                color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
                return true
            }
            mark.frame = NSRect(x: left, y: 13.5, width: 8, height: 8)
            status.frame.origin.x = left + 11
        }
        setAccessibilityLabel("\(name), \(state.text)")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { press() }
    }
    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }
}

/// The installed version with a button that copies it.
final class StatusMenuVersion: NSView {
    let version: String
    let button = NSButton()
    var highlighted = false { didSet { if highlighted != oldValue { needsDisplay = true } } }
    private let copied: String
    private let pasteboard: NSPasteboard

    init(name: String, version: String, copy: String, pasteboard: NSPasteboard) {
        self.version = version
        copied = copy
        self.pasteboard = pasteboard
        super.init(frame: NSRect(x: 0, y: 0, width: StatusMenuContent.width, height: 28))
        autoresizingMask = .width

        let label = NSTextField(labelWithString: name)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        let value = NSTextField(labelWithString: version)
        value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        value.textColor = .labelColor
        var x = StatusMenuContent.inset - 2
        for field in [label, value] {
            field.sizeToFit()
            field.frame.origin = NSPoint(x: x, y: ((bounds.height - field.frame.height) / 2).rounded())
            x = field.frame.maxX + 8
            addSubview(field)
        }

        button.isBordered = false
        // With keyboard navigation on, AppKit would focus the button and
        // preselect this row as the menu opens.
        button.refusesFirstResponder = true
        button.imagePosition = .imageOnly
        button.contentTintColor = .secondaryLabelColor
        button.target = self
        button.action = #selector(copyVersion)
        button.toolTip = "Copy version"
        button.frame = NSRect(x: bounds.width - StatusMenuContent.inset - 21, y: 2, width: 24, height: 24)
        button.autoresizingMask = .minXMargin
        addSubview(button)
        reset()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard highlighted else { return }
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        NSBezierPath(roundedRect: button.frame, xRadius: 6, yRadius: 6).fill()
    }

    func reset() { show("doc.on.doc", "Copy version") }

    @objc func copyVersion() {
        pasteboard.clearContents()
        pasteboard.setString(copied, forType: .string)
        show("checkmark", "Copied")
    }

    private func show(_ symbol: String, _ label: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        button.setAccessibilityLabel(label)
    }
}
