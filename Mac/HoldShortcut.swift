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

    /// A modifier held on its own. Stored without modifiers, which older
    /// versions refuse to bind.
    init(alone key: ModifierKey) {
        self.init(code: UInt32(key.code), modifiers: 0, key: key.label)
    }

    var loneModifier: ModifierKey? {
        modifiers == 0 ? UInt16(exactly: code).flatMap(ModifierKey.init(code:)) : nil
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

    var label: String { loneModifier?.label ?? Self.modifierLabel(modifiers) + key }

    /// The physical keys of this shortcut, modifiers first.
    var keys: [UInt16] {
        let held: [(Int, ModifierKey)] = [(controlKey, .leftControl), (optionKey, .leftOption),
                                          (shiftKey, .leftShift), (cmdKey, .leftCommand)]
        return held.filter { modifiers & UInt32($0.0) != 0 }.map(\.1.code) + [UInt16(truncatingIfNeeded: code)]
    }

    /// The name of the key that ends a chord.
    var keyName: String { key }

    /// What `code` types on the current keyboard layout.
    static func legend(for code: UInt16) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes -> String? in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            var dead: UInt32 = 0, length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
            guard status == noErr, length > 0 else { return nil }
            let text = String(utf16CodeUnits: chars, count: length).uppercased()
            return text.count == 1 && text.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil
                ? text : nil
        }
    }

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

/// One physical modifier key, told apart from its twin on the other side.
enum ModifierKey: CaseIterable, Sendable {
    case leftControl, rightControl, leftOption, rightOption
    case leftShift, rightShift, leftCommand, rightCommand

    private var spec: (code: Int, flag: NSEvent.ModifierFlags, side: UInt, label: String) {
        // `side` is the device-dependent bit from IOLLEvent.h.
        switch self {
        case .leftControl: (kVK_Control, .control, 0x0001, "Left ⌃")
        case .rightControl: (kVK_RightControl, .control, 0x2000, "Right ⌃")
        case .leftOption: (kVK_Option, .option, 0x0020, "Left ⌥")
        case .rightOption: (kVK_RightOption, .option, 0x0040, "Right ⌥")
        case .leftShift: (kVK_Shift, .shift, 0x0002, "Left ⇧")
        case .rightShift: (kVK_RightShift, .shift, 0x0004, "Right ⇧")
        case .leftCommand: (kVK_Command, .command, 0x0008, "Left ⌘")
        case .rightCommand: (kVK_RightCommand, .command, 0x0010, "Right ⌘")
        }
    }

    init?(code: UInt16) {
        guard let key = Self.allCases.first(where: { $0.code == code }) else { return nil }
        self = key
    }

    var code: UInt16 { UInt16(spec.code) }
    var label: String { spec.label }
    var flag: NSEvent.ModifierFlags { spec.flag }

    private static let sides = allCases.reduce(UInt(0)) { $0 | $1.spec.side }

    /// Every modifier held in `flags`. A source that omits side bits counts
    /// as the key that changed, or as the left one.
    static func held(_ flags: NSEvent.ModifierFlags, changed: ModifierKey? = nil) -> Set<ModifierKey> {
        var held = Set<ModifierKey>()
        let sided = flags.rawValue & sides
        for key in allCases where flags.contains(key.flag) {
            if sided & key.spec.side != 0 { held.insert(key) }
        }
        for key in allCases where flags.contains(key.flag) && !held.contains(where: { $0.flag == key.flag }) {
            held.insert(changed?.flag == key.flag ? changed! : key)
        }
        return held
    }

    static func held(in event: NSEvent) -> Set<ModifierKey> {
        held(event.modifierFlags, changed: ModifierKey(code: event.keyCode))
    }
}

/// Follows one modifier from press to release and notices when anything
/// else joins it.
struct LoneModifier {
    enum Step: Equatable { case none, began, ended, spoiled }

    private(set) var key: ModifierKey?
    private var spoiled = false
    /// Only this key counts. Nil accepts whichever is pressed first.
    let only: ModifierKey?

    init(only: ModifierKey? = nil) { self.only = only }

    var isClean: Bool { key != nil && !spoiled }

    mutating func update(_ held: Set<ModifierKey>, busy: Bool = false) -> (Step, ModifierKey?) {
        if let key {
            if held.isEmpty {
                let step: Step = spoiled ? .none : .ended
                self = LoneModifier(only: only)
                return (step, key)
            }
            return held == [key] ? (.none, key) : (spoil(), key)
        }
        guard !held.isEmpty else { return (.none, nil) }
        if let only, !held.contains(only) { return (.none, nil) }
        let first = only ?? held.first!
        key = first
        spoiled = busy || held.count > 1
        return (spoiled ? .none : .began, first)
    }

    /// Another key, click or scroll turned this into a combination.
    @discardableResult mutating func spoil() -> Step {
        guard isClean else { return .none }
        spoiled = true
        return .spoiled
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

/// A chord is bound through Carbon, which needs no permission and sees no
/// other keystrokes. A lone modifier can't be bound that way, so only then
/// does the monitor listen to global input, using the Accessibility access
/// typing already requires. It notes that other input happened, never what.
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

    // A lone modifier waits briefly so ordinary combinations never start a reading.
    private var lone: LoneModifier?
    private var loneMonitors: [Any] = []
    private var loneDelay: Task<Void, Never>?
    private var inputAtPress: UInt32 = 0
    var loneWait = Duration.milliseconds(250)
    var loneAccess: () -> Bool = { AXIsProcessTrusted() }
    var loneListens = true
    var inputCount: () -> UInt32 = ShortcutMonitor.hardwareInput
    var mouseHeld: () -> Bool = { NSEvent.pressedMouseButtons != 0 }
    private(set) var awaitsAccess = false

    struct NeedsAccess: LocalizedError {
        var errorDescription: String? {
            let pane = if #available(macOS 27, *) { "Device Control and Data Access" } else { "Accessibility" }
            return "Allow LipSync in \(pane) to use a single modifier key."
        }
    }

    private struct Unavailable: LocalizedError {
        let errorDescription: String? = "Shortcut unavailable. Try a different combination."
    }

    func register(_ shortcut: HoldShortcut, pressed: @escaping () -> Void,
                  released: @escaping () -> Void, cancelled: @escaping () -> Void) throws {
        unregister()
        if let key = shortcut.loneModifier {
            guard loneAccess() else {
                awaitsAccess = true
                throw NeedsAccess()
            }
            code = shortcut.code
            modifiers = 0
            self.pressed = pressed
            self.released = released
            self.cancelled = cancelled
            lone = LoneModifier(only: key)
            if loneListens { listen() }
            return
        }
        let target = GetApplicationEventTarget()
        guard shortcut.modifiers & UInt32(controlKey | optionKey | cmdKey) != 0,
              !reserved(shortcut.code, shortcut.modifiers) else { throw Unavailable() }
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
        guard status == noErr else { throw Unavailable() }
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

    private func listen() {
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown,
                                           .otherMouseDown, .scrollWheel]
        let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
            return event
        }
        loneMonitors = [global, local].compactMap { $0 }
    }

    private func observe(_ event: NSEvent) {
        // Text LipSync types itself is not the user's input.
        if event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) { return }
        switch event.type {
        case .flagsChanged:
            if ModifierKey(code: event.keyCode) == nil {
                // Caps Lock, fn and other toggles.
                loneInterrupted()
            } else {
                loneChanged(ModifierKey.held(in: event), busy: event.modifierFlags.contains(.function))
            }
        case .scrollWheel:
            // Let leftover momentum from an earlier scroll pass.
            if event.momentumPhase.isEmpty { loneInterrupted() }
        default:
            loneInterrupted()
        }
    }

    /// Counts presses at the hardware level, including system shortcuts
    /// that event monitors never see. Reveals nothing about which keys.
    nonisolated static func hardwareInput() -> UInt32 {
        [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].reduce(0) {
            $0 &+ CGEventSource.counterForEventType(.hidSystemState, eventType: $1)
        }
    }

    func loneChanged(_ held: Set<ModifierKey>, busy: Bool = false) {
        guard var gesture = lone else { return }
        let (step, _) = gesture.update(held, busy: gesture.key == nil && (busy || mouseHeld()))
        lone = gesture
        switch step {
        case .began:
            inputAtPress = inputCount()
            loneDelay = Task { [weak self, loneWait] in
                do { try await Task.sleep(for: loneWait) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.loneDelay = nil
                guard self.lone?.isClean == true, !self.loneMissedInput() else { return }
                self.holdChanged(down: true)
            }
        case .ended:
            stopWaiting()
            if loneMissedInput(force: true) { cancelHold() }
            holdChanged(down: false)
        case .spoiled:
            stopWaiting()
            cancelHold()
            holdChanged(down: false)
        case .none:
            break
        }
    }

    func loneInterrupted() {
        guard lone?.spoil() == .spoiled else { return }
        stopWaiting()
        cancelHold()
        holdChanged(down: false)
    }

    private func loneMissedInput(force: Bool = false) -> Bool {
        guard inputCount() != inputAtPress else { return false }
        if !force { loneInterrupted() }
        return true
    }

    private func stopWaiting() {
        loneDelay?.cancel()
        loneDelay = nil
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
        if key.id == (identifier | 1) {
            if down { cancelHold() }
            return noErr
        }
        if key.id == identifier { holdChanged(down: down) }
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
            // A lone modifier already treats Escape as other input.
            for flags in [modifiers, 0] where lone == nil && !reserved(escape, flags) {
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
                    if self.lone != nil, self.loneMissedInput() { return }
                    let state = self.keyState()
                    if check.lost(key: state.key, modifiers: state.modifiers) {
                        if let key = self.lone?.only { self.lone = LoneModifier(only: key) }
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
        if let key = lone?.only {
            let flags = NSEvent.ModifierFlags(rawValue: UInt(CGEventSource.flagsState(.combinedSessionState).rawValue))
            return (false, flags.contains(key.flag))
        }
        return (CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code)),
                HoldShortcut.held(modifiers))
    }

    /// Forget a chord whose key-up will not arrive, as after sleep.
    func abandonHold() {
        stopWaiting()
        if let key = lone?.only { lone = LoneModifier(only: key) }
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
        loneMonitors.forEach(NSEvent.removeMonitor)
        loneMonitors = []
        lone = nil
        awaitsAccess = false
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        pressed = nil
        released = nil
        cancelled = nil
        finish?()
    }

    isolated deinit {
        abandonHold()
        unregister()
    }
}
