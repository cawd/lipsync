import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox

/// Pin a single empty caret, without retrieving the document or its selected text.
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
        guard let front = NSWorkspace.shared.frontmostApplication else { return { _ in unavailable } }
        let pid = front.processIdentifier
        guard pid != getpid() else { return { _ in "Click where you want to type." } }
        guard authorized(for: front.bundleIdentifier) else { return { _ in permissionHint } }
        guard !IsSecureEventInputEnabled() else { return { _ in unavailable } }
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
        return { text in
            guard let target = await pending.value else { return unavailable }
            return await target.insert(text)
        }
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

    static func indicatorMouseDown() { indicatorClicks &+= 1 }

    static func editorClicks(left: UInt32, right: UInt32, other: UInt32) -> SIMD3<UInt32> {
        SIMD3(left &- indicatorClicks, right, other)
    }

    private static var clicks: SIMD3<UInt32> {
        func count(_ type: CGEventType) -> UInt32 {
            CGEventSource.counterForEventType(.combinedSessionState, eventType: type)
        }
        return editorClicks(left: count(.leftMouseDown), right: count(.rightMouseDown), other: count(.otherMouseDown))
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

    private func insert(_ text: String) async -> String? {
        guard !text.isEmpty, unchanged() else { return Self.changed }
        var writable = DarwinBoolean(false)
        let key = kAXSelectedTextAttribute as CFString
        // Rich web editors can acknowledge an AX write without updating their
        // input model. Deliver real text input events to the pinned process.
        if !web, AXUIElementIsAttributeSettable(field, key, &writable) == .success, writable.boolValue {
            if text.utf16.count > Self.directPiece {
                let outcome = await writePieces(text, limit: Self.directPiece) { piece, _ in
                    // A large write can outlast the usual 100 ms. Waiting for
                    // the caret after a timeout never repeats the write.
                    AXUIElementSetMessagingTimeout(field, 1)
                    let status = AXUIElementSetAttributeValue(field, key, piece as CFString)
                    AXUIElementSetMessagingTimeout(field, 0.10)
                    switch status {
                    case .success, .cannotComplete: return .sent
                    case .attributeUnsupported, .notImplemented: return .unsupported
                    default: return .failed
                    }
                }
                guard outcome == .unsupported else { return outcome.issue }
            } else {
                let status = AXUIElementSetAttributeValue(field, key, text as CFString)
                if status == .success { return await confirm(text) }
                guard status == .attributeUnsupported || status == .notImplemented else { return Self.unconfirmed }
            }
        }
        for _ in 0..<12 {
            if Self.modifiersUp { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if text.utf16.count > Self.typedPiece {
            guard CGPreflightPostEventAccess(), Self.typable(text),
                  let source = CGEventSource(stateID: .privateState) else { return Self.unsupported }
            guard unchanged() else { return Self.changed }
            return await writePieces(text, limit: Self.typedPiece) { piece, first in
                guard let chunks = Self.chunks(piece, single: web) else { return .failed }
                switch await type(chunks, from: source, patient: true) {
                case nil: return .sent
                case Self.changed where first: return .changed
                default: return .failed
                }
            }.issue
        }
        guard CGPreflightPostEventAccess(), let chunks = Self.chunks(text, single: web),
              let source = CGEventSource(stateID: .privateState) else { return Self.unsupported }
        guard unchanged() else { return Self.changed }
        if let issue = await type(chunks, from: source) { return issue }
        return await confirm(text)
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

    private func writePieces(_ text: String, limit: Int,
                             write: @escaping @MainActor (String, Bool) async -> Delivery) async -> Outcome {
        let target = PieceTarget(
            safe: safe,
            focused: focused,
            read: { Position(caret: field.caret, length: field.attribute(kAXNumberOfCharactersAttribute) as? Int) },
            write: write)
        return await Self.deliver(Self.pieces(text, limit: limit), from: Position(caret: caret, length: length),
                                  to: target)
    }

    static let typedPiece = 1024
    static let directPiece = 4096

    struct Position: Equatable {
        var caret: Int?
        var length: Int?
    }

    enum Delivery { case sent, unsupported, changed, failed }

    enum Outcome: Equatable {
        case done, unsupported, changed, unconfirmed
        @MainActor var issue: String? {
            switch self {
            case .done: nil
            case .unsupported: CursorInsertion.unsupported
            case .changed: CursorInsertion.changed
            case .unconfirmed: CursorInsertion.unconfirmed
            }
        }
    }

    struct PieceTarget {
        var safe: @MainActor () -> Bool
        var focused: @MainActor () -> Bool
        var read: @MainActor () -> Position
        var write: @MainActor (String, _ first: Bool) async -> Delivery
        var pause: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    }

    /// Write consecutive pieces, each only after the previous one moved the
    /// caret by its exact size. Stop at the first doubt and never resend.
    static func deliver(_ pieces: [String], from origin: Position, to target: PieceTarget) async -> Outcome {
        let step = 15, stall = 1500, limit = 10_000
        var start = origin
        for (index, piece) in pieces.enumerated() {
            switch await target.write(piece, index == 0) {
            case .sent: break
            case .unsupported where index == 0: return .unsupported
            case .changed where index == 0: return .changed
            default: return .unconfirmed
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
                guard target.safe() else { return .unconfirmed }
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
            guard let end = confirmed else { return .unconfirmed }
            start = end
        }
        return .done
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
        guard !text.isEmpty, text.utf16.count <= 4096,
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
