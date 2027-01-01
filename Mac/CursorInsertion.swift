import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox

/// Pin a single empty caret, without retrieving the document or its selected text.
/// Only revising a reviewed phrase reads back the span LipSync typed.
@MainActor
struct CursorInsertion {
    static var authorized: Bool { AXIsProcessTrusted() }
    static func authorized(for bundleID: String?) -> Bool {
        if #available(macOS 27.3, *), let bundleID {
            return AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionTargetBundleIdentifier as String: bundleID] as CFDictionary)
        }
        return authorized
    }
    static let permissionHint = "Allow Accessibility to type in other apps."
    static let changed = "The cursor moved. Text stayed in LipSync."
    static let unavailable = "Click a text field."
    static let unsupported = "This field doesn’t support direct typing."

    static let unconfirmed = "Couldn’t confirm typing. Check the editor before trying again."

    static func isWebEditor(bundleID: String?, electron: Bool) -> Bool {
        electron || ["com.openai.codex", "com.google.chrome", "com.microsoft.edgemac",
                     "com.brave.browser", "org.chromium.chromium", "company.thebrowser.browser"]
            .contains(bundleID?.lowercased() ?? "")
    }

    static func capture() -> (@MainActor (String) async -> String?)? {
        switch pin() {
        case .failure(let refusal): return { _ in refusal.reason }
        case .success(let pending):
            return { text in
                guard let target = await pending.value else { return unavailable }
                return await target.insert(text).issue
            }
        }
    }

    /// The same insertion, remembering where the text went so it can be revised.
    static func captureRevisable() -> (@MainActor (String) async -> Delivery)? {
        switch pin() {
        case .failure(let refusal): return { _ in Delivery(issue: refusal.reason) }
        case .success(let pending):
            return { text in
                guard let target = await pending.value else { return Delivery(issue: unavailable) }
                let result = await target.insert(text)
                if let issue = result.issue { return Delivery(issue: issue, mayHaveTyped: issue == unconfirmed) }
                let field = Field(target: target, direct: result.direct, keys: KeyWait())
                guard let typed = TypedText(text: text, start: target.caret, caret: target.field.caret,
                                            before: target.length, after: field.length()) else {
                    return Delivery(mayHaveTyped: true)
                }
                return Delivery(mayHaveTyped: true, revise: { replacement in
                    switch await typed.revise(field, to: replacement) {
                    case .revised: .revised
                    case .untouched: .untouched
                    case .uncertain: .uncertain
                    }
                }, holdWaiting: { field.keys.holdActive = $0 })
            }
        }
    }

    private struct Refusal: Error { let reason: String; init(_ reason: String) { self.reason = reason } }

    private static func pin() -> Result<Task<CursorInsertion?, Never>, Refusal> {
        guard let front = NSWorkspace.shared.frontmostApplication else { return .failure(Refusal(unavailable)) }
        let pid = front.processIdentifier
        guard pid != getpid() else { return .failure(Refusal("Click where you want to type.")) }
        guard authorized(for: front.bundleIdentifier) else { return .failure(Refusal(permissionHint)) }
        guard !IsSecureEventInputEnabled() else { return .failure(Refusal(unavailable)) }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.10)
        let framework = front.bundleURL?.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        let web = isWebEditor(bundleID: front.bundleIdentifier,
                              electron: framework.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        let initialClicks = clicks
        if web {
            AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        // Chromium may publish the focused input a few frames after the window.
        // Resolve during capture, never by looking for a new field at release.
        let pending = Task { @MainActor () -> CursorInsertion? in
            for attempt in 0..<(web ? 5 : 1) {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(40)) }
                guard !Task.isCancelled, initialClicks == clicks, !IsSecureEventInputEnabled(),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
                if let target = Self(pid: pid, app: application, web: web) { return target }
            }
            return nil
        }
        return .success(pending)
    }

    private let pid: pid_t
    private let app, window, field: AXUIElement
    private let web: Bool
    private let caret: Int
    private let length: Int?
    private let activity: SIMD3<UInt32>

    // The nonactivating pill consumes its own clicks without moving the caret.
    // Exclude just those events so clicking Stop doesn't invalidate the target.
    private static var indicatorClicks: UInt32 = 0
    private static var promptMenuClicks: UInt32 = 0

    static func indicatorMouseDown() { indicatorClicks &+= 1 }

    /// Clicks inside the correction prompt don't move the editor's caret either.
    static func promptMouseDown(secondary: Bool) {
        if secondary { promptMenuClicks &+= 1 } else { indicatorClicks &+= 1 }
    }

    /// The clicks spent opening the menu bar menu and choosing Stop Reading.
    /// Like a click on the pill, they leave the caret where it was.
    struct MenuClicks {
        var opened: SIMD3<UInt32>
        var opener: SIMD3<UInt32>
        var closed: SIMD3<UInt32>?
        var closedAt: TimeInterval?

        /// The press that opened the menu. `NSApp.currentEvent` is unreliable
        /// here, so this reads the live buttons and how recent each press was.
        static func opener(pressed: Int, sinceLeft: TimeInterval, sinceRight: TimeInterval,
                           inMenuBar: Bool) -> SIMD3<UInt32> {
            if pressed & 1 != 0 { return [1, 0, 0] }
            if pressed & 2 != 0 { return [0, 1, 0] }
            guard inMenuBar, min(sinceLeft, sinceRight) < 0.5 else { return .zero }
            return sinceLeft <= sinceRight ? [1, 0, 0] : [0, 1, 0]
        }

        /// Nil when more clicks arrived than choosing one item takes.
        func spent(now: SIMD3<UInt32>) -> SIMD3<UInt32>? {
            let during = (closed ?? now) &- opened
            guard during.z == 0, during.x <= 2, during.y <= 2, during.x + during.y <= 2 else { return nil }
            return during &+ opener
        }
    }

    private static var menuClicks: MenuClicks?

    static func menuOpened(inMenuBar: Bool) {
        func since(_ type: CGEventType) -> TimeInterval {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
        }
        menuClicks = MenuClicks(opened: allClicks, opener: MenuClicks.opener(
            pressed: NSEvent.pressedMouseButtons, sinceLeft: since(.leftMouseDown),
            sinceRight: since(.rightMouseDown), inMenuBar: inMenuBar))
    }

    /// AppKit may report the close before it sends the chosen action.
    static func menuClosed() {
        menuClicks?.closed = allClicks
        menuClicks?.closedAt = ProcessInfo.processInfo.systemUptime
    }

    static func forgetMenuClicks() { menuClicks = nil }

    /// Call before stopping a reading from the menu.
    static func excludeMenuClicks() {
        defer { menuClicks = nil }
        guard let menu = menuClicks else { return }
        if let closedAt = menu.closedAt, ProcessInfo.processInfo.systemUptime - closedAt > 1 { return }
        guard let spent = menu.spent(now: allClicks) else { return }
        indicatorClicks &+= spent.x
        promptMenuClicks &+= spent.y
    }

    static func editorClicks(left: UInt32, right: UInt32, other: UInt32) -> SIMD3<UInt32> {
        SIMD3(left &- indicatorClicks, right &- promptMenuClicks, other)
    }

    private static var allClicks: SIMD3<UInt32> {
        func count(_ type: CGEventType) -> UInt32 {
            CGEventSource.counterForEventType(.combinedSessionState, eventType: type)
        }
        return SIMD3(count(.leftMouseDown), count(.rightMouseDown), count(.otherMouseDown))
    }

    private static var clicks: SIMD3<UInt32> {
        let all = allClicks
        return editorClicks(left: all.x, right: all.y, other: all.z)
    }

    private static func input(_ app: AXUIElement, web: Bool) -> AXUIElement? {
        let field = app.element(kAXFocusedUIElementAttribute)
        if web, field == nil || field?.isContainer == true {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.1)
            if let element = system.element(kAXFocusedUIElementAttribute), !element.isContainer { return element }
        }
        return field
    }

    private init?(pid: pid_t, app: AXUIElement, web: Bool) {
        self.web = web
        self.pid = pid
        self.app = app
        activity = Self.clicks
        guard let window = app.element(kAXFocusedWindowAttribute) ?? (web ? app.element(kAXMainWindowAttribute) : nil),
              let field = Self.input(app, web: web) else { return nil }
        AXUIElementSetMessagingTimeout(field, 0.10)
        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == pid,
              field.isTextInput, let caret = field.caret else { return nil }
        if let container = field.element(kAXWindowAttribute), !CFEqual(container, window) { return nil }
        self.window = window
        self.field = field
        self.caret = caret
        length = field.attribute(kAXNumberOfCharactersAttribute) as? Int
    }

    private func focused() -> Bool {
        guard !Task.isCancelled, Self.authorized, !IsSecureEventInputEnabled(), activity == Self.clicks,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = app.element(kAXFocusedWindowAttribute) ?? (web ? app.element(kAXMainWindowAttribute) : nil),
              CFEqual(current, window),
              let input = Self.input(app, web: web), CFEqual(input, field),
              input.isTextInput else { return false }
        return true
    }

    private func unchanged() -> Bool {
        focused() && field.caret == caret && (field.attribute(kAXNumberOfCharactersAttribute) as? Int) == length
    }

    private static let modifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static var modifiersUp: Bool { NSEvent.modifierFlags.intersection(modifiers).isEmpty }

    private func insert(_ text: String) async -> (issue: String?, direct: Bool) {
        guard !text.isEmpty, unchanged() else { return (Self.changed, false) }
        var writable = DarwinBoolean(false)
        let key = kAXSelectedTextAttribute as CFString
        // Rich web editors can acknowledge an AX write without updating their
        // input model. Deliver real text input events to the pinned process.
        if !web, AXUIElementIsAttributeSettable(field, key, &writable) == .success, writable.boolValue {
            let status = AXUIElementSetAttributeValue(field, key, text as CFString)
            if status == .success { return (await confirm(text), true) }
            guard status == .attributeUnsupported || status == .notImplemented else { return (Self.unconfirmed, true) }
        }
        return (await type(text), false)
    }

    private func type(_ text: String) async -> String? {
        for _ in 0..<12 {
            if Self.modifiersUp { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard CGPreflightPostEventAccess(), let plan = Self.plan(text, single: web),
              let source = CGEventSource(stateID: .privateState) else { return Self.unsupported }
        guard unchanged() else { return Self.changed }
        let target = PieceTarget(
            safe: safe,
            focused: focused,
            read: { Position(caret: field.caret, length: field.attribute(kAXNumberOfCharactersAttribute) as? Int) },
            write: { piece, first in
                guard let chunks = Self.chunks(piece, single: web) else { return .failed }
                switch await type(chunks, from: source, patient: true) {
                case nil: return .sent
                case Self.changed where first: return .changed
                default: return .failed
                }
            })
        return await Self.run(plan, from: Position(caret: caret, length: length), pieces: target) { chunks in
            if let issue = await type(chunks, from: source) { return issue }
            return await confirm(text)
        }
    }

    private func type(_ chunks: [[UInt16]], from source: CGEventSource, patient: Bool = false) async -> String? {
        for (index, chunk) in chunks.enumerated() {
            if index > 0 && index.isMultiple(of: 8) {
                try? await Task.sleep(for: .milliseconds(5))
                if patient {
                    // A busy editor can miss one query. Hold further keys until it answers.
                    var tries = 0
                    while !focused() {
                        tries += 1
                        guard tries < 20, safe(), Self.modifiersUp else { return Self.unconfirmed }
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                } else {
                    guard focused() else { return Self.unconfirmed }
                }
            }
            guard !Task.isCancelled, activity == Self.clicks, !IsSecureEventInputEnabled(),
                  Self.modifiersUp,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                return index == 0 ? Self.changed : Self.unconfirmed
            }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                return Self.unconfirmed
            }
            for event in [down, up] {
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                event.postToPid(pid)
            }
        }
        return nil
    }

    // Checks that need no reply from the editor.
    private func safe() -> Bool {
        !Task.isCancelled && Self.authorized && !IsSecureEventInputEnabled() && activity == Self.clicks &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    static let singleLimit = 4096
    static let typedPiece = 1024

    enum Plan: Equatable {
        case single([[UInt16]])
        case pieces([String])
    }

    /// Some editors accept text without reporting exact caret movement, so
    /// anything that fit in one insertion before still goes in whole.
    static func plan(_ text: String, single: Bool) -> Plan? {
        if text.utf16.count <= singleLimit { return chunks(text, single: single).map(Plan.single) }
        return typable(text) ? .pieces(pieces(text, limit: typedPiece)) : nil
    }

    static func run(_ plan: Plan, from origin: Position, pieces target: PieceTarget,
                    single: ([[UInt16]]) async -> String?) async -> String? {
        switch plan {
        case .single(let chunks): await single(chunks)
        case .pieces(let pieces): await deliver(pieces, from: origin, to: target)
        }
    }

    struct Position: Equatable {
        var caret: Int?
        var length: Int?
    }

    enum PieceDelivery { case sent, changed, failed }

    struct PieceTarget {
        var safe: @MainActor () -> Bool
        var focused: @MainActor () -> Bool
        var read: @MainActor () -> Position
        var write: @MainActor (String, _ first: Bool) async -> PieceDelivery
        var pause: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    }

    /// Write consecutive pieces, each only after the previous one moved the
    /// caret by its exact size. Stop at the first doubt and never resend.
    static func deliver(_ pieces: [String], from origin: Position, to target: PieceTarget) async -> String? {
        let step = 15, stall = 1500, limit = 10_000
        var start = origin
        for (index, piece) in pieces.enumerated() {
            switch await target.write(piece, index == 0) {
            case .sent: break
            case .changed where index == 0: return changed
            default: return unconfirmed
            }
            let size = piece.utf16.count
            let last = index == pieces.count - 1
            var seen = start
            var idle = 0, waited = 0
            var confirmed: Position?
            while confirmed == nil && idle < stall && waited < limit {
                await target.pause(.milliseconds(step))
                waited += step
                idle += step
                guard target.safe() else { return unconfirmed }
                guard target.focused() else { continue }
                let now = target.read()
                // Continue only from a known caret, never over a selection.
                if advanced(by: size, from: start.caret ?? 0, to: now.caret, before: start.length, after: now.length),
                   last || now.caret != nil {
                    confirmed = now
                } else if (now.caret ?? 0) > (seen.caret ?? 0) || (now.length ?? 0) > (seen.length ?? 0) {
                    seen = now
                    idle = 0
                }
            }
            guard let end = confirmed else { return unconfirmed }
            start = end
        }
        return nil
    }

    /// Split on character boundaries. Prefer ending on the last letter of a
    /// word, since rich editors may drop or defer a trailing space.
    static func pieces(_ text: String, limit: Int) -> [String] {
        var result = [String]()
        var begin = text.startIndex, index = begin
        var size = 0
        var wordEnd: String.Index?
        var prior: Character?
        while index < text.endIndex {
            let character = text[index]
            let units = character.utf16.count
            if size + units > limit && index > begin {
                let cut = wordEnd ?? index
                result.append(String(text[begin..<cut]))
                begin = cut
                index = cut
                size = 0
                wordEnd = nil
                prior = nil
                continue
            }
            if let prior, !prior.isWhitespace, character.isWhitespace, size > limit / 2 { wordEnd = index }
            size += units
            prior = character
            index = text.index(after: index)
        }
        if begin < text.endIndex { result.append(String(text[begin...])) }
        return result
    }

    // Observe only the caret and length. Never read back the document or
    // retry an ambiguous write, which could insert the same phrase twice.
    private func confirm(_ text: String) async -> String? {
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(45))
            guard focused() else { break }
            if Self.advanced(by: text.utf16.count, from: caret, to: field.caret,
                             before: length, after: field.attribute(kAXNumberOfCharactersAttribute) as? Int) {
                return nil
            }
        }
        return Self.unconfirmed
    }

    /// Revises a confirmed insertion in the field that received it.
    @MainActor private struct Field: EditableField {
        let target: CursorInsertion
        let direct: Bool
        let keys: KeyWait

        private var modifiersHeld: Bool {
            !NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        }

        func isFocused() -> Bool { target.focused() }
        func selection() -> NSRange? { target.field.selectedRange }
        func length() -> Int? { target.field.attribute(kAXNumberOfCharactersAttribute) as? Int }
        func pause() async { try? await Task.sleep(for: .milliseconds(50)) }

        /// Reads only the span LipSync typed.
        func text(in range: NSRange) -> String? {
            var span = CFRange(location: range.location, length: range.length)
            guard let value = AXValueCreate(.cfRange, &span) else { return nil }
            var result: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(target.field, kAXStringForRangeParameterizedAttribute as CFString,
                                                          value, &result) == .success, let found = result as? String {
                return found
            }
            return nil
        }

        func selectedText() -> String? { target.field.attribute(kAXSelectedTextAttribute) as? String }

        func select(_ range: NSRange) -> Bool {
            var span = CFRange(location: range.location, length: range.length)
            guard let value = AXValueCreate(.cfRange, &span) else { return false }
            return AXUIElementSetAttributeValue(target.field, kAXSelectedTextRangeAttribute as CFString, value) == .success
        }

        func prepare(_ replacement: String) async -> Bool {
            if direct { return true }
            guard CGPreflightPostEventAccess(),
                  replacement.isEmpty || CursorInsertion.chunks(replacement, single: target.web) != nil else { return false }
            // A chord that answered the prompt may still be held.
            return await keys.released(held: { modifiersHeld }, step: { try? await Task.sleep(for: .milliseconds(20)) })
        }

        func overwriteSelection(with replacement: String) async -> WriteResult {
            if direct {
                let status = AXUIElementSetAttributeValue(target.field, kAXSelectedTextAttribute as CFString,
                                                          replacement as CFString)
                switch status {
                case .success: return .written
                case .attributeUnsupported, .notImplemented: return .refused
                default: return .uncertain
                }
            }
            guard let source = CGEventSource(stateID: .privateState) else { return .refused }
            let chunks: [[UInt16]?] = replacement.isEmpty ? [nil]
                : (CursorInsertion.chunks(replacement, single: target.web) ?? []).map { $0 }
            guard !chunks.isEmpty else { return .refused }
            for (index, chunk) in chunks.enumerated() {
                if index > 0 && index.isMultiple(of: 8) {
                    try? await Task.sleep(for: .milliseconds(5))
                    guard target.focused() else { return .uncertain }
                }
                guard !Task.isCancelled, target.activity == CursorInsertion.clicks, !IsSecureEventInputEnabled(),
                      !modifiersHeld, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else {
                    return index == 0 ? .refused : .uncertain
                }
                let key = CGKeyCode(chunk == nil ? kVK_Delete : 0)
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
                    return index == 0 ? .refused : .uncertain
                }
                for event in [down, up] {
                    event.flags = []
                    if let chunk { event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk) }
                    event.postToPid(target.pid)
                }
            }
            return .written
        }
    }

    static func advanced(by size: Int, from start: Int, to end: Int?, before: Int?, after: Int?) -> Bool {
        guard size > 0 else { return false }
        if let end, end >= start, end - start == size { return true }
        if let before, let after, before >= 0, after >= before, after - before == size { return true }
        return false
    }

    static func typable(_ text: String) -> Bool {
        !text.isEmpty && !text.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0)
                || (0xF700...0xF8FF).contains($0.value)
        }) && !text.contains { $0.utf16.count > 20 }
    }

    static func chunks(_ text: String, single: Bool = false) -> [[UInt16]]? {
        guard !text.isEmpty, text.utf16.count <= singleLimit,
              !text.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0)
                    || (0xF700...0xF8FF).contains($0.value)
              }) else { return nil }
        var result = [[UInt16]]()
        var chunk = [UInt16]()
        for character in text {
            let units = character.utf16
            guard units.count <= 20 else { return nil }
            if !chunk.isEmpty && (single || chunk.count + units.count > 20) {
                result.append(chunk)
                chunk = []
            }
            chunk.append(contentsOf: units)
        }
        result.append(chunk)
        return result
    }

}

private extension AXUIElement {
    func attribute(_ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &result) == .success else { return nil }
        return result
    }

    func element(_ name: String) -> AXUIElement? {
        guard let raw = attribute(name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    var isContainer: Bool {
        ["AXGroup", "AXWindow", "AXWebArea"].contains(attribute(kAXRoleAttribute) as? String ?? "")
    }

    var isTextInput: Bool {
        guard let role = attribute(kAXRoleAttribute) as? String,
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role) ||
                attribute("AXEditable") as? Bool == true,
              attribute(kAXEnabledAttribute) as? Bool != false,
              attribute("AXEditable") as? Bool != false,
              attribute("AXProtectedContent") as? Bool != true else { return false }
        var subrole: CFTypeRef?
        switch AXUIElementCopyAttributeValue(self, kAXSubroleAttribute as CFString, &subrole) {
        case .attributeUnsupported, .noValue: return true
        case .success: return (subrole as? String).map { $0 != kAXSecureTextFieldSubrole } ?? false
        default: return false
        }
    }

    var selectedRange: NSRange? {
        let ranges = attribute(kAXSelectedTextRangesAttribute) as? [CFTypeRef]
        guard (ranges?.count ?? 0) <= 1 else { return nil }
        var range = CFRange()
        guard let raw = attribute(kAXSelectedTextRangeAttribute) ?? ranges?.first,
              CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &range),
              range.length >= 0, range.location >= 0, range.location != NSNotFound else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    var caret: Int? {
        let ranges = attribute(kAXSelectedTextRangesAttribute) as? [CFTypeRef]
        guard (ranges?.count ?? 0) <= 1 else { return nil }
        var range = CFRange()
        guard let raw = attribute(kAXSelectedTextRangeAttribute) ?? ranges?.first,
              CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &range),
              range.length == 0, range.location >= 0, range.location != NSNotFound else { return nil }
        return range.location
    }
}
