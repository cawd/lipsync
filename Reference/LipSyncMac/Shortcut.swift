import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import SwiftUI

private struct Shortcut: Codable {
    let code: UInt32
    let modifiers: UInt32
    let key: String

    static let standard = Shortcut(code: UInt32(kVK_RightOption), modifiers: 0, key: "Right Option")
    var rightOption: Bool { code == kVK_RightOption && modifiers == 0 }

    var label: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + key
    }

    var valid: Bool {
        rightOption || (code < 128 && !key.isEmpty && modifiers & UInt32(controlKey | optionKey | cmdKey) != 0)
    }

    static func read(_ event: NSEvent) -> Self {
        let flags = event.modifierFlags
        var modifiers: UInt32 = 0
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }

        let names = [kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫",
                     kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_DownArrow: "↓", kVK_UpArrow: "↑",
                     kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟"]
        let functions = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                         kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        let code = Int(event.keyCode)
        let function = functions.firstIndex(of: code).map { "F\($0 + 1)" }
        let character = event.characters(byApplyingModifiers: [])?.uppercased()
        let key = names[code] ?? function ?? character ?? ""
        return Shortcut(code: UInt32(code), modifiers: modifiers, key: key)
    }

    // Carbon registration alone doesn't detect all macOS keyboard preferences.
    var reserved: Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
              let entries = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        return entries.contains {
            $0[kHISymbolicHotKeyEnabled] as? Bool == true &&
            $0[kHISymbolicHotKeyCode] as? UInt32 == code &&
            $0[kHISymbolicHotKeyModifiers] as? UInt32 == modifiers
        }
    }
}

/// A generic Option flag remains down if the other Option key is held.
/// For keyboards that omit side bits, use the physical key code and generic flag.
private enum OptionChange {
    case press, release, cancel

    init(code: Int, flags: CGEventFlags) {
        let left = flags.rawValue & UInt64(NX_DEVICELALTKEYMASK) != 0
        let right = flags.rawValue & UInt64(NX_DEVICERALTKEYMASK) != 0
        let others: CGEventFlags = [.maskCommand, .maskControl, .maskShift, .maskSecondaryFn]
        guard code == kVK_RightOption, !left, flags.intersection(others).isEmpty else {
            self = .cancel
            return
        }
        self = right || flags.contains(.maskAlternate) ? .press : .release
    }
}

@MainActor
final class ShortcutController: NSObject, ObservableObject {
    private static let defaultsKey = "LipSyncMac.shortcut"
    private static let signature: OSType = 0x4C53594E // LSYN
    @Published private var shortcut: Shortcut
    @Published fileprivate private(set) var recording = false
    @Published private(set) var error: String?
    var label: String { shortcut.label }
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    var onCancel: (() -> Void)?
    fileprivate var isDefault: Bool { shortcut.rightOption }
    @Published private(set) var localOnly = false
    private var permissionWatch: Task<Void, Never>?

    private var tap: CFMachPort?
    private var localMonitor: Any?
    private var recordingOption = false

    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private var generation: UInt32 = 0
    private var held = false

    override init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode(Shortcut.self, from: data), saved.valid {
            shortcut = saved
        } else {
            shortcut = .standard
        }
        super.init()
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(interrupted(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(appResigned(_:)),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(retryMonitoring(_:)),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    func start() {
        guard handler == nil else { return }
        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr else {
                return OSStatus(eventNotHandledErr)
            }
            let controller = Unmanaged<ShortcutController>.fromOpaque(context).takeUnretainedValue()
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            return MainActor.assumeIsolated { controller.handle(id, down: down) }
        }, events.count, events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else {
            error = "Couldn’t listen for the shortcut (\(status))."
            return
        }
        error = bind(shortcut) ?? permissionMessage
    }

    func stop() {
        recording = false
        unbind()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    isolated deinit {
        if let tap { CFMachPortInvalidate(tap) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
    }

    private func bind(_ candidate: Shortcut) -> String? {
        if candidate.rightOption {
            listenForOption()
            return nil
        }
        guard !candidate.reserved else { return "macOS already uses \(candidate.label)." }
        generation &+= 1
        let id = EventHotKeyID(signature: Self.signature, id: generation)
        let result = RegisterEventHotKey(candidate.code, candidate.modifiers, id, GetApplicationEventTarget(),
                                         OptionBits(kEventHotKeyExclusive), &registration)
        guard result == noErr else {
            registration = nil
            return "\(candidate.label) is unavailable. Try another shortcut."
        }
        return nil
    }

    private func unbind() {
        permissionWatch?.cancel()
        permissionWatch = nil
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        localOnly = false
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
        apply(.cancel)
    }

    private func apply(_ change: OptionChange) {
        if change == .press {
            guard !held else { return }
            held = true
            onPress?()
        } else {
            guard held else { return }
            held = false
            if change == .release { onRelease?() } else { onCancel?() }
        }
    }

    @objc private func interrupted(_ note: Notification) { apply(.cancel) }

    @objc private func appResigned(_ note: Notification) {
        if localOnly { apply(.cancel) }
        cancelRecording()
    }

    private var permissionMessage: String? {
        guard localOnly else { return nil }
        return CGPreflightListenEventAccess()
            ? "Access granted. Quit and reopen LipSync to connect Right Option."
            : "Turn on LipSync in Input Monitoring for Right Option to work in other apps."
    }

    // The request API may silently return false after the first prompt.
    // A button click must always lead to a visible path to the setting.
    fileprivate static func openMonitoringSettings(request: () -> Void, open: (URL) -> Bool) -> Bool {
        request()
        let base = "x-apple.systempreferences:com.apple.preference.security"
        for suffix in ["?Privacy_ListenEvent", "?Privacy"] {
            if let url = URL(string: base + suffix), open(url) { return true }
        }
        return false
    }

    func requestMonitoring() {
        let opened = Self.openMonitoringSettings(request: {
            if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        }, open: { NSWorkspace.shared.open($0) })
        if !opened { error = "Open System Settings → Privacy & Security → Input Monitoring and enable LipSync." }
        watchForAccess()
    }

    private func watchForAccess() {
        guard localOnly, permissionWatch == nil else { return }
        permissionWatch = Task { [weak self] in
            // The user may return to their editor without ever focusing LipSync.
            for _ in 0..<90 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.localOnly else { return }
                if CGPreflightListenEventAccess() {
                    self.retryMonitoring(nil)
                    return
                }
            }
            self?.permissionWatch = nil
        }
    }

    @objc private func retryMonitoring(_ note: Notification?) {
        guard shortcut.rightOption, !recording, handler != nil else { return }
        let permitted = CGPreflightListenEventAccess()
        if localOnly {
            guard permitted else { watchForAccess(); return }
        } else if permitted, let tap, CGEvent.tapIsEnabled(tap: tap) {
            return
        }
        unbind()
        error = bind(shortcut) ?? permissionMessage
    }

    // A passive tap covers foreground and background holds without swallowing
    // keystrokes. For ordinary key-downs, only the event type is inspected.
    private func listenForOption() {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        if CGPreflightListenEventAccess(),
           let port = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                        eventsOfInterest: CGEventMask(mask), callback: { _, type, event, context in
                guard let context else { return nil }
                let controller = Unmanaged<ShortcutController>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated {
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        controller.apply(.cancel)
                        if let tap = controller.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    } else if type == .flagsChanged {
                        controller.apply(OptionChange(code: Int(event.getIntegerValueField(.keyboardEventKeycode)),
                                                      flags: event.flags))
                    } else if type == .keyDown {
                        controller.apply(.cancel)
                    }
                }
                return Unmanaged.passUnretained(event)
           }, userInfo: Unmanaged.passUnretained(self).toOpaque()) {
            tap = port
            let source = CFMachPortCreateRunLoopSource(nil, port, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
        } else {
            localOnly = true
            if !CGPreflightListenEventAccess() { watchForAccess() }
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
                self?.apply(event.type == .flagsChanged
                    ? OptionChange(code: Int(event.keyCode), flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)))
                    : .cancel)
                return event
            }
        }
    }

    private func handle(_ id: EventHotKeyID, down: Bool) -> OSStatus {
        guard registration != nil, id.signature == Self.signature, id.id == generation else {
            return OSStatus(eventNotHandledErr)
        }
        apply(down ? .press : .release)
        return noErr
    }

    fileprivate func beginRecording() {
        if handler == nil { start() }
        guard handler != nil else { return }
        recording = true
        recordingOption = false
        error = nil
        unbind()
    }

    fileprivate func cancelRecording() {
        guard recording else { return }
        recording = false
        error = bind(shortcut) ?? permissionMessage
    }

    fileprivate func record(_ event: NSEvent) {
        guard recording else { return }
        if event.type == .flagsChanged {
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
            let change = OptionChange(code: Int(event.keyCode), flags: flags)
            if recordingOption && change == .release { save(.standard) }
            recordingOption = change == .press
            return
        }
        recordingOption = false
        guard !event.isARepeat else { return }
        if event.keyCode == kVK_Escape { cancelRecording(); return }
        save(Shortcut.read(event))
    }

    func reset() {
        beginRecording()
        if recording { save(.standard) }
    }

    private func save(_ candidate: Shortcut) {
        guard candidate.valid else {
            error = "Use Right Option alone or include Control, Option, or Command."
            return
        }
        if let conflict = bind(candidate) {
            error = conflict
            return
        }
        recording = false
        shortcut = candidate
        error = permissionMessage
        UserDefaults.standard.set(try? JSONEncoder().encode(candidate), forKey: Self.defaultsKey)
    }
}

/// The recorder accepts events only while it has focus and normal bindings are suspended.
private final class RecorderButton: NSButton {
    weak var controller: ShortcutController?
    override var acceptsFirstResponder: Bool { true }

    @objc func toggleRecording() {
        guard let controller else { return }
        if controller.recording { controller.cancelRecording() }
        else if window?.makeFirstResponder(self) == true { controller.beginRecording() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard controller?.recording == true, window?.firstResponder === self, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        controller?.record(event)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        if controller?.recording == true { controller?.record(event) }
        else { super.flagsChanged(with: event) }
    }

    override func keyDown(with event: NSEvent) {
        if controller?.recording == true { controller?.record(event) }
        else { super.keyDown(with: event) }
    }

    override func resignFirstResponder() -> Bool {
        controller?.cancelRecording()
        return super.resignFirstResponder()
    }
}

import Combine

/// A real key window lets the local fallback receive both edges of a hold,
/// even before the user grants Input Monitoring for other apps.
@MainActor
final class ShortcutWindow: NSWindowController, NSWindowDelegate {
    private let controller: ShortcutController
    private let recorder = RecorderButton(title: "", target: nil, action: #selector(RecorderButton.toggleRecording))
    private let reset = NSButton(title: "Reset", target: nil, action: #selector(resetShortcut))
    private let status = NSTextField(wrappingLabelWithString: "")
    private let monitoring = NSButton(title: "Open Input Monitoring…", target: nil, action: #selector(openMonitoring))
    private var observation: AnyCancellable?

    init(controller: ShortcutController) {
        self.controller = controller
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 200),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "Keyboard Shortcut"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        recorder.controller = controller
        recorder.target = recorder
        recorder.bezelStyle = .rounded
        recorder.controlSize = .large
        recorder.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)
        recorder.imagePosition = .imageLeading
        recorder.setAccessibilityLabel("Record hold-to-type shortcut")
        reset.target = self
        monitoring.target = self

        let row = NSStackView(views: [recorder, reset])
        row.orientation = .horizontal
        let hint = NSTextField(wrappingLabelWithString: "Hold the shortcut here to try it, or click the button to record a new one.")
        hint.alignment = .center
        status.alignment = .center
        status.textColor = .secondaryLabelColor
        status.font = .preferredFont(forTextStyle: .caption1)
        let stack = NSStackView(views: [hint, row, status, monitoring])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = panel.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            hint.widthAnchor.constraint(equalToConstant: 300),
            status.widthAnchor.constraint(equalTo: hint.widthAnchor)
        ])
        panel.center()
        observation = controller.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("Programmatic window") }

    private func refresh() {
        recorder.title = controller.recording ? "Press shortcut…" : controller.label
        recorder.setAccessibilityValue(recorder.title)
        reset.isHidden = controller.isDefault || controller.recording
        monitoring.isHidden = !controller.localOnly
        status.stringValue = controller.error ?? (controller.recording
            ? "Press Escape to cancel." : "Global shortcut ready")
    }

    @objc private func resetShortcut() { controller.reset() }
    @objc private func openMonitoring() { controller.requestMonitoring() }
    func windowWillClose(_ notification: Notification) { controller.cancelRecording() }
    func windowDidResignKey(_ notification: Notification) { controller.cancelRecording() }
}
