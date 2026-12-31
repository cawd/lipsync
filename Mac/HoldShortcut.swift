import AppKit
import Carbon.HIToolbox

/// Carbon binds a physical key. Keep its display name from the keyboard layout
/// used when recording, without including the Option or Shift transformations.
struct HoldShortcut: Codable, Equatable {
    fileprivate let code: UInt32
    fileprivate let modifiers: UInt32
    private let key: String

    static let defaultValue = HoldShortcut(code: UInt32(kVK_Space),
                                           modifiers: UInt32(controlKey | optionKey), key: "Space")

    private init(code: UInt32, modifiers: UInt32, key: String) {
        self.code = code
        self.modifiers = modifiers
        self.key = key
    }

    init?(event: NSEvent) {
        guard event.type == .keyDown, !event.isARepeat,
              !event.modifierFlags.contains(.function) else { return nil }
        let flags = event.modifierFlags
        guard !flags.intersection([.control, .option, .command]).isEmpty else { return nil }
        let modifiers = Self.modifierCodes(flags)
        let key: String
        if event.keyCode == kVK_Space {
            key = "Space"
        } else {
            guard let text = event.characters(byApplyingModifiers: []), text.count == 1,
                  text.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil
            else { return nil }
            key = text.uppercased()
        }
        // Don't turn a common editing or app command into a recording gesture.
        guard modifiers != cmdKey || !"ACFHMNOQSVWXZ,.".contains(key) else { return nil }
        self.init(code: UInt32(event.keyCode), modifiers: modifiers, key: key)
    }

    private static func modifierCodes(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var codes: UInt32 = 0
        if flags.contains(.control) { codes |= UInt32(controlKey) }
        if flags.contains(.option) { codes |= UInt32(optionKey) }
        if flags.contains(.command) { codes |= UInt32(cmdKey) }
        if flags.contains(.shift) { codes |= UInt32(shiftKey) }
        return codes
    }

    static func modifierLabel(_ flags: NSEvent.ModifierFlags) -> String {
        modifierLabel(modifierCodes(flags))
    }

    private static func modifierLabel(_ modifiers: UInt32) -> String {
        var prefix = ""
        if modifiers & UInt32(controlKey) != 0 { prefix += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { prefix += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { prefix += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { prefix += "⌘" }
        return prefix
    }

    var label: String { Self.modifierLabel(modifiers) + key }

    fileprivate static func held(_ modifiers: UInt32) -> Bool {
        let state = CGEventSource.flagsState(.combinedSessionState)
        var flags = NSEvent.ModifierFlags()
        if state.contains(.maskControl) { flags.insert(.control) }
        if state.contains(.maskAlternate) { flags.insert(.option) }
        if state.contains(.maskCommand) { flags.insert(.command) }
        if state.contains(.maskShift) { flags.insert(.shift) }
        return modifierCodes(flags) & modifiers == modifiers
    }
}

/// Detects a key-up that macOS never delivered. Each signal counts only
/// after it was seen down, and must read as up on consecutive checks.
struct HoldWatch {
    private var sawKey = false
    private var sawModifiers = false
    private var misses = 0

    mutating func lost(key: Bool, modifiers: Bool) -> Bool {
        sawKey = sawKey || key
        sawModifiers = sawModifiers || modifiers
        let up = (sawKey && !key) || (sawModifiers && !modifiers)
        misses = up ? misses + 1 : 0
        return misses >= 2
    }
}

/// Subscribe only to the registered chord. No event tap, recording permission
/// or global stream of unrelated keystrokes is needed.
@MainActor
final class ShortcutMonitor {
    private static let signature: OSType = 0x4C53594E // LSYN
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var escapes: [EventHotKeyRef] = []
    private var identifier: UInt32 = 0
    private var modifiers: UInt32 = 0
    private var code: UInt32 = 0
    private var pressed: (() -> Void)?
    private var released: (() -> Void)?
    private var cancelled: (() -> Void)?
    private var keyDown = false
    private var active = false
    private var watch: Task<Void, Never>?
    var isReading: () -> Bool = { true }
    var watchInterval = Duration.milliseconds(250)
    var probe: ((_ code: UInt32, _ modifiers: UInt32) -> (key: Bool, modifiers: Bool))?
    private var handsFreeEscape: EventHotKeyRef?
    private var handsFreeCancel: (() -> Void)?
    private static let handsFreeID: UInt32 = 0xFFFF_FFFF

    private struct Unavailable: LocalizedError {
        let errorDescription: String? = "Shortcut unavailable. Try a different combination."
    }

    func register(_ shortcut: HoldShortcut, pressed: @escaping () -> Void,
                  released: @escaping () -> Void, cancelled: @escaping () -> Void) throws {
        unregister()
        guard shortcut.modifiers & UInt32(controlKey | optionKey | cmdKey) != 0,
              !reserved(shortcut.code, shortcut.modifiers), installHandler() else { throw Unavailable() }
        identifier &+= 2
        guard let ref = bind(shortcut.code, shortcut.modifiers, identifier) else {
            unregister()
            throw Unavailable()
        }
        self.hotKey = ref
        self.code = shortcut.code
        self.modifiers = shortcut.modifiers
        self.pressed = pressed
        self.released = released
        self.cancelled = cancelled
    }

    private func installHandler() -> Bool {
        guard handler == nil else { return true }
        let target = GetApplicationEventTarget()
        var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(target, { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr
            else { return OSStatus(eventNotHandledErr) }
            let monitor = Unmanaged<ShortcutMonitor>.fromOpaque(context).takeUnretainedValue()
            let down = GetEventKind(event) == kEventHotKeyPressed
            return MainActor.assumeIsolated { monitor.handle(key, down: down) }
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if status != noErr { handler = nil }
        return status == noErr
    }

    private func removeIdleHandler() {
        guard hotKey == nil, handsFreeEscape == nil, let handler else { return }
        RemoveEventHandler(handler)
        self.handler = nil
    }

    /// Bind plain Escape while a hands-free reading captures, even when
    /// the hold shortcut is turned off. Nil releases the binding.
    func bindHandsFreeEscape(_ cancel: (() -> Void)?) {
        if let handsFreeEscape { UnregisterEventHotKey(handsFreeEscape) }
        handsFreeEscape = nil
        handsFreeCancel = nil
        defer { removeIdleHandler() }
        let escape = UInt32(kVK_Escape)
        guard let cancel, !reserved(escape, 0), installHandler(),
              let ref = bind(escape, 0, Self.handsFreeID) else { return }
        handsFreeEscape = ref
        handsFreeCancel = cancel
    }

    private func bind(_ code: UInt32, _ modifiers: UInt32, _ id: UInt32) -> EventHotKeyRef? {
        let key = EventHotKeyID(signature: Self.signature, id: id)
        var ref: EventHotKeyRef?
        guard RegisterEventHotKey(code, modifiers, key, GetApplicationEventTarget(),
                                  OptionBits(kEventHotKeyExclusive), &ref) == noErr else { return nil }
        return ref
    }

    private func reserved(_ code: UInt32, _ modifiers: UInt32) -> Bool {
        // Force Quit and Force Quit Front Application must stay available.
        if code == kVK_Escape, modifiers & ~UInt32(shiftKey) == UInt32(cmdKey | optionKey) {
            return true
        }
        var keys: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&keys) == noErr,
              let values = keys?.takeRetainedValue() as? [[String: Any]] else { return false }
        return values.contains {
            $0[kHISymbolicHotKeyEnabled as String] as? Bool == true &&
            $0[kHISymbolicHotKeyCode as String] as? UInt32 == code &&
            $0[kHISymbolicHotKeyModifiers as String] as? UInt32 == modifiers
        }
    }

    private func handle(_ key: EventHotKeyID, down: Bool) -> OSStatus {
        guard key.signature == Self.signature else { return OSStatus(eventNotHandledErr) }
        if key.id == Self.handsFreeID {
            if down, let cancel = handsFreeCancel {
                bindHandsFreeEscape(nil)
                cancel()
            }
            return noErr
        }
        if key.id == (identifier | 1) {
            if down { cancelHold() }
            return noErr
        }
        guard key.id == identifier else { return noErr }
        holdChanged(down: down)
        return noErr
    }

    func cancelHold() {
        guard active else { return }
        endHold()
        cancelled?()
    }

    func holdChanged(down: Bool) {
        guard keyDown != down else { return }
        keyDown = down
        if down {
            pressed?()
            guard keyDown, isReading() else { return }
            active = true
            let escape = UInt32(kVK_Escape)
            // Escape can arrive with the original modifiers still down.
            for flags in [modifiers, 0] where !reserved(escape, flags) {
                if let ref = bind(escape, flags, identifier | 1) { escapes.append(ref) }
            }
            // The hold lasts as long as the chord stays down. Finish it if
            // macOS loses the key-up, so Escape never stays registered.
            var check = HoldWatch()
            let initial = keyState()
            _ = check.lost(key: initial.key, modifiers: initial.modifiers)
            let interval = watchInterval
            watch = Task { [weak self, check] in
                var check = check
                while true {
                    do { try await Task.sleep(for: interval) } catch { return }
                    guard !Task.isCancelled, let self, self.active else { return }
                    let state = self.keyState()
                    if check.lost(key: state.key, modifiers: state.modifiers) {
                        self.holdChanged(down: false)
                        return
                    }
                }
            }
        } else if active {
            endHold()
            released?()
        }
    }

    private func keyState() -> (key: Bool, modifiers: Bool) {
        if let probe { return probe(code, modifiers) }
        return (CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code)),
                HoldShortcut.held(modifiers))
    }

    /// Forget a chord whose key-up will not arrive, as after sleep.
    func abandonHold() {
        keyDown = false
        endHold()
    }

    func endHold() {
        active = false
        watch?.cancel()
        watch = nil
        escapes.forEach { UnregisterEventHotKey($0) }
        escapes.removeAll()
    }

    func unregister() {
        // Losing the binding mid-hold finishes the reading like a release.
        let finish = active ? released : nil
        abandonHold()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        removeIdleHandler()
        pressed = nil
        released = nil
        cancelled = nil
        finish?()
    }

    isolated deinit {
        abandonHold()
        bindHandsFreeEscape(nil)
        unregister()
    }
}
