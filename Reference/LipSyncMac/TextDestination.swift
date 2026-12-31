import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import os

enum PasteHost {
    case native, chromium, electron, t3

    init(bundleID: String?, electron: Bool = false) {
        switch bundleID?.lowercased() {
        case "net.imput.helium", "com.google.chrome", "com.microsoft.edgemac", "com.brave.browser",
             "org.chromium.chromium", "company.thebrowser.browser":
            self = .chromium
        case "com.t3tools.t3code": self = .t3
        default: self = electron ? .electron : .native
        }
    }

    /// Page content can supply its own AX label. Only trust the browser's
    /// toolbar or a known address control outside the page, never an HTML input.
    func addressField(role: String, ancestors: [String], labels: [String]) -> Bool {
        guard self == .chromium, [kAXTextFieldRole, kAXComboBoxRole].contains(role),
              !ancestors.contains("AXWebArea") else { return false }
        let known = ["omnibox", "omniboxviewviews", "address and search bar", "address bar",
                     "search or type url", "search or enter address"]
        guard ancestors.contains(kAXToolbarRole) || ancestors.contains(kAXWindowRole) else { return false }
        return labels.contains { label in
            let name = label.lowercased()
            return known.contains(name) || name.hasPrefix("search google or type a url")
        }
    }
}

struct PasteSelection {
    let range: NSRange?
    let count: Int?
    let address: Bool

    init?(range: NSRange?, count: Int?, address: Bool, host: PasteHost) {
        if let count, count < 0 { return nil }
        self.count = count
        self.address = address && host == .chromium
        if self.address && (count ?? 0) == 0, let range, range.length == 0,
           range.location == NSNotFound || range.location == -1 {
            self.range = NSRange(location: 0, length: 0)
        } else if let range {
            guard range.location >= 0, range.location != NSNotFound, range.location <= (count ?? Int.max),
                  range.length == 0 || (self.address && range.location == 0 && range.length == count) else { return nil }
            self.range = range
        } else {
            guard host != .native else { return nil }
            self.range = nil
        }
    }

    // Require two end-of-field carets and an exact UTF-16 change. Unknown
    // ranges are fine for ordinary paste but never for conversation context.
    func follows(_ before: Self, inserted: String) -> Bool {
        guard !address, !before.address, !inserted.isEmpty,
              let old = before.count, let new = count, new >= old,
              new - old == inserted.utf16.count,
              before.range == NSRange(location: old, length: 0),
              range == NSRange(location: new, length: 0) else { return false }
        return true
    }

    func matches(_ other: Self) -> Bool {
        // An AX tree may become available during recognition. It must never
        // introduce a selection we didn't see when the shortcut was held.
        if let range {
            guard other.range == range else { return false }
        } else if (other.range?.length ?? 0) > 0 { return false }
        return (!address || other.address) && (count == nil || count == other.count)
    }
}

/// Single-use. Never switch apps, read the field value, or send Return.
@MainActor
final class TextDestination {
    static var authorized: Bool { AXIsProcessTrusted() }

    static func requestAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    private let pid: pid_t
    private let window: AXUIElement
    private let field: AXUIElement?
    private let host: PasteHost
    private let selection: PasteSelection
    private let activity: [UInt32]
    private var consumed = false

    /// Chromium can take a moment to publish its accessibility tree. Pin
    /// the app and input sequence before waiting, including for manual retries.
    struct Pending {
        fileprivate let pid: pid_t
        fileprivate let activity: [UInt32]

        @MainActor func resolve() -> TextDestination? {
            guard activity == TextDestination.inputCounts(),
                  let target = TextDestination(pid: pid), target.unchanged else { return nil }
            return target
        }
    }

    static func prepare() -> Pending? {
        guard authorized, !IsSecureEventInputEnabled(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pid = front.processIdentifier
        let pending = Pending(pid: pid, activity: inputCounts())
        if host(for: front) != .native {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        return pending
    }

    private static func host(for app: NSRunningApplication) -> PasteHost {
        let framework = app.bundleURL?.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        return PasteHost(bundleID: app.bundleIdentifier,
                         electron: framework.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
    }

    private static func inputCounts() -> [UInt32] {
        [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].map {
            CGEventSource.counterForEventType(.combinedSessionState, eventType: $0)
        }
    }

    private init?(pid: pid_t) {
        guard Self.authorized, !IsSecureEventInputEnabled(),
              let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
              pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        self.pid = pid
        activity = Self.inputCounts()
        host = Self.host(for: front)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        let focused = app.element(kAXFocusedWindowAttribute)
        guard let window = focused ?? (host == .native ? nil : app.element(kAXMainWindowAttribute)) else { return nil }
        self.window = window

        // Chromium may expose a window first, then the actual focused input.
        // Only use a second focus source if the first is missing or a container.
        var target = app.element(kAXFocusedUIElementAttribute)
        if host != .native, target == nil || target?.isContainer == true {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.15)
            if let focused = system.element(kAXFocusedUIElementAttribute), !focused.isContainer {
                target = focused
            }
        }
        var address = false
        if let element = target {
            AXUIElementSetMessagingTimeout(element, 0.2)
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  element.isNonsecure, element.attribute(kAXEnabledAttribute) as? Bool != false,
                  let role = element.attribute(kAXRoleAttribute) as? String else { return nil }
            if let container = element.element(kAXWindowAttribute), !CFEqual(container, window) { return nil }
            if [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role) {
                if host == .chromium { address = element.isAddressField(role: role, host: host) }
            } else if host != .native && element.isContainer {
                if element.attribute("AXEditable") as? Bool != true { target = nil }
            } else { return nil }
        }
        let range = target?.selectionRange
        var count = target?.attribute(kAXNumberOfCharactersAttribute) as? Int
        if address, count == nil, (range?.length ?? 0) > 0 {
            count = target?.firstLineLength
        }
        guard target != nil || host != .native,
              let selection = PasteSelection(range: range, count: count, address: address, host: host) else { return nil }
        self.selection = selection
        self.field = target
    }

    // Accessibility uses a top-left origin on the primary display. AppKit
    // uses a bottom-left origin. Pick the screen containing most of the editor.
    var screen: NSScreen? {
        guard let origin = window.attribute(kAXPositionAttribute),
              let size = window.attribute(kAXSizeAttribute),
              CFGetTypeID(origin) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              let main = NSScreen.screens.first else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(origin as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        point.y = main.frame.maxY - point.y - dimensions.height
        let editor = CGRect(origin: point, size: dimensions)
        func area(_ screen: NSScreen) -> CGFloat {
            let overlap = screen.frame.intersection(editor)
            return overlap.width * overlap.height
        }
        return NSScreen.screens.filter { area($0) > 0 }.max { area($0) < area($1) }
    }

    private var unchanged: Bool {
        !Task.isCancelled && activity == Self.inputCounts() && Self.authorized && !IsSecureEventInputEnabled()
            && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private func resolved() -> TextDestination? {
        guard unchanged, let current = TextDestination(pid: pid), CFEqual(current.window, window),
              selection.matches(current.selection), current.field != nil || host == .t3 else { return nil }
        if let field {
            guard let now = current.field, CFEqual(field, now) else { return nil }
        }
        return unchanged ? current : nil
    }

    static func valid(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !text.unicodeScalars.contains {
                $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0)
                    || (0xF700...0xF8FF).contains($0.value)
            }
    }

    /// A short-lived receipt for our own successful insertion. Never fetch
    /// AXValue, selected text, clipboard contents or other document context.
    struct Receipt {
        fileprivate let pid: pid_t
        fileprivate let window: AXUIElement
        fileprivate let field: AXUIElement
        fileprivate let prefix: String
        fileprivate let before: PasteSelection
        fileprivate let activity: [UInt32]
        fileprivate let expires: ContinuousClock.Instant
    }

    func receipt(prefix: String) -> Receipt? {
        guard consumed, let field, !selection.address, let count = selection.count,
              selection.range == NSRange(location: count, length: 0) else { return nil }
        return Receipt(pid: pid, window: window, field: field, prefix: prefix, before: selection,
                       activity: Self.inputCounts(), expires: .now.advanced(by: .seconds(30)))
    }

    func continues(_ receipt: Receipt, previous: String) -> Bool {
        guard ContinuousClock.now < receipt.expires, unchanged, receipt.pid == pid,
              activity == receipt.activity, let field, CFEqual(window, receipt.window),
              CFEqual(field, receipt.field), selection.follows(receipt.before, inserted: receipt.prefix + previous)
        else { return false }
        return true
    }

    /// Never retry after a dispatched event or an ambiguous AX write.
    func insert(_ text: String) async -> String? {
        let changed = "Focus changed. Use Copy to paste the phrase."
        guard !consumed, Self.valid(text) else { return changed }
        consumed = true
        // A chord's modifier can still be physically held when its key goes up.
        for _ in 0..<12 {
            if Self.modifiersUp { break }
            guard unchanged else { return changed }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard Self.modifiersUp, let target = resolved() else { return changed }
        if host == .native, let field {
            var writable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success,
               writable.boolValue {
                guard target.resolved() != nil else { return changed }
                let status = AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString)
                if status == .success { return nil }
                guard status == .attributeUnsupported || status == .notImplemented else {
                    return "Couldn’t confirm insertion. Check the editor."
                }
            }
        }
        let canPost = CGPreflightPostEventAccess()
        let command = canPost ? nil : pasteCommand()
        guard canPost || command != nil else { return "Paste isn’t available. Check Accessibility or use Copy." }
        guard target.resolved() != nil else { return changed }
        guard let clipboard = TemporaryPaste(text, board: .general,
                                            trackRead: RunLoop.main.currentMode == .default) else {
            // A promised file, oversized snapshot, or denied pasteboard read must
            // leave the original untouched. Only type into a resolved text field.
            guard canPost, target.field != nil, let events = Self.unicodeEvents(text),
                  target.resolved() != nil, Self.modifiersUp else {
                return "Couldn’t preserve the clipboard. Use Copy."
            }
            for event in events { event.postToPid(pid) }
            return await target.confirm()
        }
        guard target.resolved() != nil, clipboard.ownsContents, Self.modifiersUp else {
            clipboard.restore()
            return changed
        }
        let sent: Bool
        if let command {
            sent = AXUIElementPerformAction(command, kAXPressAction as CFString) == .success
        } else {
            sent = await target.postPaste(using: clipboard)
        }
        Task { @MainActor in await clipboard.restoreAfterPaste() }
        guard sent else { return "Couldn’t confirm paste. Check the editor." }
        return await target.confirm()
    }

    private static var modifiersUp: Bool {
        NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
    }

    private func confirm() async -> String? {
        guard let before = selection.range, let field else { return nil }
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled || IsSecureEventInputEnabled() { break }
            if let now = field.selectionRange, now.location > before.location, now.location != NSNotFound { return nil }
            if let length = selection.count, let count = field.attribute(kAXNumberOfCharactersAttribute) as? Int,
               count != length { return nil }
        }
        return "Couldn’t confirm paste. Check the editor."
    }

    // A normal Command chord through the system event stream lets Chromium
    // and Electron process the editor's paste handler and undo stack.
    private func postPaste(using clipboard: TemporaryPaste) async -> Bool {
        guard let press = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Command), keyDown: true),
              let release = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Command), keyDown: false),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return false }
        press.type = .flagsChanged
        release.type = .flagsChanged
        press.flags = .maskCommand
        down.flags = .maskCommand
        up.flags = .maskCommand
        release.flags = []
        press.post(tap: .cghidEventTap)
        defer { release.post(tap: .cghidEventTap) }
        try? await Task.sleep(for: .milliseconds(3))
        guard unchanged, clipboard.ownsContents else { return false }
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(3))
        up.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(3))
        return true
    }

    static func unicodeEvents(_ text: String) -> [CGEvent]? {
        guard valid(text), let source = CGEventSource(stateID: .privateState) else { return nil }
        var events: [CGEvent] = []
        var units: [UInt16] = []
        for character in text {
            let next = character.utf16
            guard next.count <= 20 else { return nil }
            if units.count + next.count > 20 {
                guard appendStroke(units) else { return nil }
                units.removeAll(keepingCapacity: true)
            }
            units.append(contentsOf: next)
        }
        return appendStroke(units) ? events : nil

        func appendStroke(_ chunk: [UInt16]) -> Bool {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { return false }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                events.append(event)
            }
            return true
        }
    }

    // A standard Edit > Paste command remains usable when the system permits
    // Accessibility actions but requires separate approval to post key events.
    private func pasteCommand() -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        guard let bar = app.element(kAXMenuBarAttribute) else { return nil }
        for heading in bar.children.prefix(16) {
            guard let menu = heading.children.first else { continue }
            for item in menu.children.prefix(64) {
                guard (item.attribute(kAXMenuItemCmdCharAttribute) as? String)?.uppercased() == "V",
                      item.attribute(kAXMenuItemCmdModifiersAttribute) as? Int == 0,
                      item.attribute(kAXEnabledAttribute) as? Bool != false else { continue }
                return item
            }
        }
        return nil
    }
}

/// Let slow editors request the phrase before restoring the old clipboard.
/// The service callback only supplies data. It never waits for the consumer.
private final class PasteTextProvider: NSObject, NSPasteboardItemDataProvider {
    private let text: String
    private let requested = OSAllocatedUnfairLock(initialState: false)
    var wasRead: Bool { requested.withLock { $0 } }

    init(_ text: String) { self.text = text }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        if item.setString(text, forType: type) { requested.withLock { $0 = true } }
    }
}

/// Keep the original pasteboard in memory only. Avoid damaging promised data,
/// unreadable formats or a newer clipboard change from the user.
@MainActor
final class TemporaryPaste {
    private static var pending: [NSPasteboard.Name: TemporaryPaste] = [:]
    private static let filePromises: Set<String> = [
        "com.apple.pasteboard.promised-file-url",
        "com.apple.pasteboard.promised-file-content-type",
        "com.apple.pasteboard.promised-suggested-file-name",
        "com.apple.nsfilepromiseitemmetadata"
    ]
    private let board: NSPasteboard
    private let provider: PasteTextProvider?
    var awaitingRead: Bool { provider?.wasRead == false }
    private var saved: [NSPasteboardItem] = []
    private var change = -1
    var ownsContents: Bool { board.changeCount == change }

    init?(_ text: String, board: NSPasteboard, trackRead: Bool = false) {
        self.board = board
        provider = trackRead ? PasteTextProvider(text) : nil
        let version = board.changeCount
        if let previous = Self.pending[board.name], previous.ownsContents {
            // Never adopt a preceding transient transcription as the user's copy.
            saved = previous.saved
        } else {
            guard let items = board.pasteboardItems else { return nil }
            var size = 0
            for item in items {
                let copy = NSPasteboardItem()
                guard !item.types.isEmpty, !item.types.contains(where: {
                    Self.filePromises.contains($0.rawValue.lowercased())
                }) else { return nil }
                for type in item.types {
                    guard let data = item.data(forType: type) else { return nil }
                    size += data.count
                    guard size <= 32 * 1024 * 1024, copy.setData(data, forType: type) else { return nil }
                }
                saved.append(copy)
            }
        }
        let payload = NSPasteboardItem()
        let ready = provider.map { payload.setDataProvider($0, forTypes: [.string]) }
            ?? payload.setString(text, forType: .string)
        guard ready,
              payload.setData(Data(), forType: .init("org.nspasteboard.TransientType")),
              version == board.changeCount else { return nil }
        let cleared = board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([payload]) else {
            if board.changeCount == cleared, !saved.isEmpty { board.writeObjects(saved) }
            return nil
        }
        change = board.changeCount
        Self.pending[board.name] = self
    }

    func restoreAfterPaste() async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        try? await Task.sleep(for: .milliseconds(500))
        while awaitingRead && ownsContents && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        restore()
    }

    static func restoreAll() {
        for paste in Array(pending.values) { paste.restore() }
    }

    func restore() {
        guard Self.pending[board.name] === self else { return }
        Self.pending[board.name] = nil
        guard ownsContents else { return }
        board.prepareForNewContents(with: .currentHostOnly)
        if !saved.isEmpty { board.writeObjects(saved) }
        change = -1
    }
}

private extension AXUIElement {
    func attribute(_ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &value) == .success else { return nil }
        return value
    }

    func element(_ key: String) -> AXUIElement? {
        guard let value = attribute(key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    var children: [AXUIElement] { attribute(kAXChildrenAttribute) as? [AXUIElement] ?? [] }

    var isNonsecure: Bool {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(self, kAXSubroleAttribute as CFString, &value) {
        case .noValue, .attributeUnsupported: return true
        case .success:
            guard let name = value as? String else { return false }
            return name != kAXSecureTextFieldSubrole
        default: return false
        }
    }

    var isContainer: Bool {
        ["AXWebArea", "AXGroup", "AXWindow"].contains(attribute(kAXRoleAttribute) as? String ?? "")
    }

    func isAddressField(role: String, host: PasteHost) -> Bool {
        var parents = [String]()
        var current = self
        for _ in 0..<16 {
            guard let parent = current.element(kAXParentAttribute),
                  let name = parent.attribute(kAXRoleAttribute) as? String else { break }
            parents.append(name)
            if name == "AXWebArea" || name == kAXWindowRole { break }
            current = parent
        }
        let labels = [kAXIdentifierAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXPlaceholderValueAttribute]
            .compactMap { attribute($0) as? String }
        return host.addressField(role: role, ancestors: parents, labels: labels)
    }

    // A Chromium omnibox is single-line. Some builds omit AXNumberOfCharacters
    // but expose its extent through AXRangeForLine, without disclosing the URL.
    var firstLineLength: Int? {
        var value: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyParameterizedAttributeValue(self, kAXRangeForLineParameterizedAttribute as CFString,
                                                        0 as NSNumber, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range), range.location == 0 else { return nil }
        return range.length
    }

    // Malformed and multi-range selections fail closed, even in web editors
    // where an unavailable range is otherwise normal.
    var selectionRange: NSRange? {
        let invalid = NSRange(location: -1, length: 1)
        func unpack(_ value: CFTypeRef) -> NSRange {
            var range = CFRange()
            guard CFGetTypeID(value) == AXValueGetTypeID(),
                  AXValueGetValue(value as! AXValue, .cfRange, &range) else { return invalid }
            return NSRange(location: range.location, length: range.length)
        }
        var selection: NSRange?
        if let ranges = attribute(kAXSelectedTextRangesAttribute) {
            guard let list = ranges as? [CFTypeRef], list.count <= 1 else { return invalid }
            if let first = list.first { selection = unpack(first) }
        }
        if let range = attribute(kAXSelectedTextRangeAttribute) {
            let primary = unpack(range)
            if let selection, selection != primary { return invalid }
            return primary
        }
        return selection
    }
}
