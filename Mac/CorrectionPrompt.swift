import AppKit
import Carbon.HIToolbox
import Observation
import SwiftUI

/// Asks beside the floating pill whether a low-confidence phrase was right.
/// The prompt never takes keyboard focus until the user chooses to edit.
@MainActor final class CorrectionPrompt {
    private let session = CorrectionPromptSession()
    private let keys = CorrectionHotKeys()
    private var stage: CorrectionStage?
    private var leaving: CorrectionStage?
    private var timer: Timer?
    private var anchor = NSRect.zero
    private var attached = false
    private var observers: [NSObjectProtocol] = []

    init() {}

    var isPresented: Bool { session.isPresented }
    /// Called whenever editing begins, including from the global shortcut,
    /// which local event monitors never see.
    var onBeginEditing: (@MainActor () -> Void)?
    /// Every click the prompt receives, including stragglers while it closes.
    var onMouseDown: ((_ secondary: Bool) -> Void)?
    /// Where the pill rests now, or nil while it is unavailable. When set,
    /// the prompt follows this instead of looking for the pill's window.
    var pillAnchor: (@MainActor () -> NSRect?)?
    /// True from the moment the prompt appears until its card has nearly
    /// folded back into the pill, including while an outcome is shown.
    var onAttachment: (@MainActor (Bool) -> Void)?
    /// When true, a correction or discard waits for `settle(issue:)` before closing.
    var awaitsRevision = false
    /// Frees the global chords, for example while another shortcut is recorded.
    var shortcutsSuspended = false {
        didSet {
            guard shortcutsSuspended != oldValue, let stage, session.model?.isEditing == false else { return }
            if shortcutsSuspended {
                keys.unregister()
                stage.state.shortcuts = [:]
            } else {
                bindKeys()
            }
        }
    }

    /// The window of the open prompt, or of the one that is closing.
    static func owns(_ window: NSWindow?) -> Bool { window is CorrectionPanel }

    /// Report how a correction or discard went. An issue is shown before closing.
    /// Returns false when the prompt is gone and the issue went unseen.
    @discardableResult
    func settle(issue: String?) -> Bool { leaving?.settle(issue: issue) ?? false }

    private func attach(_ on: Bool) {
        guard attached != on else { return }
        attached = on
        onAttachment?(on)
    }

    /// pillFrame in screen coordinates. Calls completion exactly once.
    /// Presenting again dismisses the current prompt first.
    func present(phrase: String, anchor pillFrame: NSRect, completion: @escaping @MainActor (CorrectionAnswer) -> Void) {
        close(animated: false)
        let voiceOver = NSWorkspace.shared.isVoiceOverEnabled
        guard session.begin(phrase: phrase, now: Self.now, extended: voiceOver, completion: completion),
              let model = session.model else { return }

        anchor = pillFrame
        attach(true)

        let stage = CorrectionStage(model: model)
        self.stage = stage
        stage.state.perform = { [weak self] action in self?.perform(action) }
        stage.panel.onMouseDown = onMouseDown
        stage.panel.onKey = { [weak self] key in self?.perform(key) }
        stage.panel.onKeyChange = { [weak stage] key in stage?.state.focused = key }
        stage.place(anchor: anchor, in: Self.area(for: anchor))
        bindKeys()
        observe()
        stage.show()
        startTimer()
        if voiceOver { announce(stage.state.announcement) }
    }

    func dismiss() {   // completes with .dismissed if presented
        session.dismiss { [weak self] _ in self?.close(animated: true) }
    }

    /// Keeps the prompt beside the pill after it moves.
    func move(anchor pillFrame: NSRect) {
        guard let stage, pillFrame != anchor else { return }
        anchor = pillFrame
        stage.place(anchor: anchor, in: Self.area(for: anchor))
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func area(for rect: NSRect) -> NSRect {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) }
            ?? NSScreen.screens.min { a, b in
                hypot(a.frame.midX - center.x, a.frame.midY - center.y)
                    < hypot(b.frame.midX - center.x, b.frame.midY - center.y)
            }
        return screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    }

    private func perform(_ action: CorrectionAction) {
        guard let stage, let before = session.model else { return }
        let now = Self.now
        if case .submit = action, before.isEditing, let live = stage.editor.liveText {
            session.apply { $0.update(live) }
        }
        session.apply(teardown: { [weak self] answer in
            self?.close(animated: true, answer: answer)
        }) { model in
            switch action {
            case .confirm: model.confirm()
            case .submit: model.submit()
            case .edit(let range): model.beginEditing(selecting: range, at: now)
            case .change(let text): model.update(text)
            case .escape: model.escape(at: now)
            case .dismiss: model.dismiss()
            case .discard: model.discard()
            case .hover(let inside): model.setHovering(inside, at: now)
            case .tick: model.tick(at: now)
            }
        }
        guard self.stage === stage, let model = session.model else { return }
        stage.update(model, now: now)
        if model.isEditing && !before.isEditing {
            keys.unregister()
            stage.state.shortcuts = [:]
            stage.focusEditor(selecting: model.selection)
            onBeginEditing?()
        } else if before.isEditing && !model.isEditing {
            stage.releaseFocus()
            bindKeys()
        }
    }

    private func bindKeys() {
        guard !shortcutsSuspended else { return }
        stage?.state.shortcuts = keys.register { [weak self] command in
            switch command {
            case .confirm: self?.perform(.confirm)
            case .edit: self?.perform(.edit(nil))
            case .discard: self?.perform(.discard)
            }
        }
    }

    private func startTimer() {
        let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard let stage else { return }
        if let frame = pillAnchor?() { move(anchor: frame) }
        let inside = stage.cardFrame.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
        if inside != session.model?.hovering { perform(.hover(inside)) }
        perform(.tick)
    }

    private func observe() {
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let stage = self.stage else { return }
                if let frame = self.pillAnchor?() { self.anchor = frame }
                stage.place(anchor: self.anchor, in: Self.area(for: self.anchor))
            }
        })
    }

    private func close(animated: Bool, answer: CorrectionAnswer = .dismissed) {
        timer?.invalidate()
        timer = nil
        keys.unregister()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        leaving?.remove()
        leaving = nil
        guard let stage else { return attach(false) }
        self.stage = nil
        stage.state.perform = { _ in }
        stage.panel.onMouseDown = onMouseDown
        stage.panel.onKey = { _ in }
        // Hand the keyboard back before the caller acts on the answer.
        stage.releaseFocus(restore: animated)
        guard animated else { stage.remove(); return attach(false) }
        leaving = stage
        stage.leave(answer: answer, waiting: awaitsRevision && answer.revises, folding: { [weak self, weak stage] in
            if let self, self.leaving === stage { self.attach(false) }
        }) { [weak self, weak stage] in
            if self?.leaving === stage { self?.leaving = nil }
        }
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }

    isolated deinit {
        timer?.invalidate()
        observers.forEach(NotificationCenter.default.removeObserver)
        stage?.remove()
        leaving?.remove()
    }
}

enum CorrectionAction {
    case confirm, submit, edit(NSRange?), change(String), escape, dismiss, discard, hover(Bool), tick
}

enum CorrectionCommand: UInt32, CaseIterable {
    case confirm = 1, edit, discard

    var code: UInt32 {
        switch self {
        case .confirm: UInt32(kVK_Return)
        case .edit: UInt32(kVK_ANSI_E)
        case .discard: UInt32(kVK_Delete)
        }
    }

    var key: String {
        switch self {
        case .confirm: "↩"
        case .edit: "E"
        case .discard: "⌫"
        }
    }

    var spokenKey: String {
        switch self {
        case .confirm: "Return"
        case .edit: "E"
        case .discard: "Delete"
        }
    }
}

struct CorrectionShortcut: Equatable {
    let label: String
    let spoken: String

    static func standard(_ command: CorrectionCommand, voiceOver: Bool = false) -> Self {
        // VoiceOver owns Control-Option.
        voiceOver
            ? Self(label: "⌃⌘" + command.key, spoken: "Control Command \(command.spokenKey)")
            : Self(label: "⌃⌥" + command.key, spoken: "Control Option \(command.spokenKey)")
    }
}

/// Temporary global chords, registered only while a prompt waits for an answer.
@MainActor
private final class CorrectionHotKeys {
    private static let signature: OSType = 0x4C534352 // LSCR
    private var handler: EventHandlerRef?
    private var refs: [EventHotKeyRef] = []
    private var action: ((CorrectionCommand) -> Void)?

    func register(_ action: @escaping (CorrectionCommand) -> Void) -> [CorrectionCommand: CorrectionShortcut] {
        unregister()
        let target = GetApplicationEventTarget()
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        let status = InstallEventHandler(target, { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr
            else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<CorrectionHotKeys>.fromOpaque(context).takeUnretainedValue()
            return MainActor.assumeIsolated {
                guard key.signature == CorrectionHotKeys.signature else { return OSStatus(eventNotHandledErr) }
                if let command = CorrectionCommand(rawValue: key.id) { owner.action?(command) }
                return noErr
            }
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { handler = nil; return [:] }
        self.action = action

        let voiceOver = NSWorkspace.shared.isVoiceOverEnabled
        let modifiers = UInt32(controlKey | (voiceOver ? cmdKey : optionKey))
        let taken = Self.reserved()
        var bound: [CorrectionCommand: CorrectionShortcut] = [:]
        for command in CorrectionCommand.allCases where !taken.contains([command.code, modifiers]) {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: command.rawValue)
            if RegisterEventHotKey(command.code, modifiers, id, target,
                                   OptionBits(kEventHotKeyExclusive), &ref) == noErr, let ref {
                refs.append(ref)
                bound[command] = .standard(command, voiceOver: voiceOver)
            }
        }
        return bound
    }

    /// System shortcuts and the user's own hold-to-read chord.
    private static func reserved() -> Set<[UInt32]> {
        struct Hold: Decodable { let code: UInt32; let modifiers: UInt32 }
        var result = Set<[UInt32]>()
        if let data = UserDefaults.standard.data(forKey: "holdShortcut"),
           let hold = try? JSONDecoder().decode(Hold.self, from: data) {
            result.insert([hold.code, hold.modifiers])
        }
        var keys: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&keys) == noErr,
              let values = keys?.takeRetainedValue() as? [[String: Any]] else { return result }
        for value in values where value[kHISymbolicHotKeyEnabled as String] as? Bool == true {
            if let code = value[kHISymbolicHotKeyCode as String] as? UInt32,
               let modifiers = value[kHISymbolicHotKeyModifiers as String] as? UInt32 {
                result.insert([code, modifiers])
            }
        }
        return result
    }

    func unregister() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
        action = nil
    }

    isolated deinit { unregister() }
}

// MARK: Window

final class CorrectionPanel: NSPanel {
    var allowsKey = false
    var onKey: (CorrectionAction) -> Void = { _ in }
    var onKeyChange: (Bool) -> Void = { _ in }
    var onMouseDown: ((_ secondary: Bool) -> Void)?
    var closing = false

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Check phrase"
        // Just beneath the pill, so the card appears to come out from under it.
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        canHide = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        becomesKeyOnlyIfNeeded = true
        setAccessibilitySubrole(.floatingWindow)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func becomeKey() {
        super.becomeKey()
        onKeyChange(true)
    }

    override func resignKey() {
        super.resignKey()
        onKeyChange(false)
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown: onMouseDown?(false)
        case .rightMouseDown: onMouseDown?(true)
        default: break
        }
        if closing {
            switch event.type {
            case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged:
                return
            default: break
            }
        }
        if event.type == .keyDown, allowsKey {
            let editor = firstResponder as? NSTextView
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if editor?.hasMarkedText() != true {
                switch Int(event.keyCode) {
                case kVK_Return, kVK_ANSI_KeypadEnter:
                    if flags.isEmpty || flags == .command {
                        if !event.isARepeat { onKey(.submit) }
                        return
                    }
                case kVK_Escape:
                    if !event.isARepeat { onKey(.escape) }
                    return
                default: break
                }
            }
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) {
        if allowsKey { onKey(.escape) }
    }

    // An accessory app may have no Edit menu to route these.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard allowsKey, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        var selector: Selector?
        if flags == .command {
            switch key {
            case "a": selector = #selector(NSText.selectAll(_:))
            case "c": selector = #selector(NSText.copy(_:))
            case "v": selector = #selector(NSTextView.pasteAsPlainText(_:))
            case "x": selector = #selector(NSText.cut(_:))
            case "z": selector = Selector(("undo:"))
            default: break
            }
        } else if flags == [.command, .shift], key == "z" {
            selector = Selector(("redo:"))
        }
        if let selector, let responder = firstResponder, responder.tryToPerform(selector, with: self) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class CorrectionHost: NSHostingView<CorrectionStageView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor @Observable
final class CorrectionState {
    var model: CorrectionPromptModel
    var fraction: Double = 1
    var shortcuts: [CorrectionCommand: CorrectionShortcut] = [:]
    var focused = false
    var progress: CGFloat = 0
    var outcome: CorrectionAnswer?
    var issue: String?
    var reduceMotion = false
    var canvas = CGSize.zero
    var card = CGRect.zero
    var pill = CGRect.zero
    var side = CorrectionPromptLayout.Side.above
    var tail: CGFloat = 0
    var textHeight: CGFloat = 20
    @ObservationIgnored var perform: (CorrectionAction) -> Void = { _ in }

    init(model: CorrectionPromptModel) { self.model = model }

    var announcement: String {
        var parts = ["Is this right? \(model.phrase)."]
        if let s = shortcuts[.confirm] { parts.append("\(s.spoken) to confirm.") }
        if let s = shortcuts[.edit] { parts.append("\(s.spoken) to edit.") }
        if let s = shortcuts[.discard] { parts.append("\(s.spoken) to discard.") }
        return parts.joined(separator: " ")
    }
}

enum CorrectionMetrics {
    static let width: CGFloat = 400
    static let padding: CGFloat = 16
    static let header: CGFloat = 20
    static let spacing: CGFloat = 12
    static let footer: CGFloat = 30
    static let fieldInsetX: CGFloat = 12
    static let fieldInsetY: CGFloat = 10
    static let maxText: CGFloat = 120
    static let radius: CGFloat = 16
    static let shadow: CGFloat = 28
    static let chrome = 2 * padding + header + 2 * spacing + 2 * fieldInsetY + footer
    static var font: NSFont { .systemFont(ofSize: 15) }
}

@MainActor
final class CorrectionStage {
    let state: CorrectionState
    let panel = CorrectionPanel()
    let editor = CorrectionEditor()
    private(set) var cardFrame = NSRect.zero
    private var anchor = NSRect.zero
    private var area = NSRect.zero
    private var exit: Task<Void, Never>?
    private var waiting = false

    init(model: CorrectionPromptModel, reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        state = CorrectionState(model: model)
        state.reduceMotion = reduceMotion
        editor.show(model.phrase)
        editor.onPick = { [weak state] range in state?.perform(.edit(range)) }
        editor.onChange = { [weak state] text in state?.perform(.change(text)) }
        editor.onFocus = { [weak self] in self?.takeFocus() }
        let host = CorrectionHost(rootView: CorrectionStageView(state: state, editor: editor))
        host.sizingOptions = []
        host.safeAreaRegions = []
        panel.contentView = host
    }

    private var cardSize: CGSize {
        let width = min(CorrectionMetrics.width, area.width - 2 * CorrectionPromptLayout.margin)
        let textWidth = width - 2 * (CorrectionMetrics.padding + CorrectionMetrics.fieldInsetX)
        let height = min(CorrectionMetrics.maxText, editor.measure(width: max(40, textWidth)))
        if state.textHeight != height { state.textHeight = height }
        return CGSize(width: width, height: CorrectionMetrics.chrome + height)
    }

    func place(anchor: NSRect, in area: NSRect) {
        self.anchor = anchor
        self.area = area
        let size = cardSize
        let layout = CorrectionPromptLayout(pill: anchor, size: size, in: area)
        // A fixed canvas leaves room for growth while editing and for the shadow.
        let largest = CorrectionPromptLayout(
            pill: anchor, size: CGSize(width: size.width, height: CorrectionMetrics.chrome + CorrectionMetrics.maxText),
            in: area)
        let canvas = largest.frame.union(anchor)
            .insetBy(dx: -CorrectionMetrics.shadow, dy: -CorrectionMetrics.shadow).integral
        cardFrame = layout.frame
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            state.canvas = canvas.size
            state.card = CorrectionPromptLayout.local(layout.frame, in: canvas)
            // The visible capsule sits two points inside the pill window.
            state.pill = CorrectionPromptLayout.local(anchor.insetBy(dx: 2, dy: 2), in: canvas)
            state.side = layout.side
            state.tail = layout.tail
        }
        if panel.frame != canvas { panel.setFrame(canvas, display: true) }
    }

    func update(_ model: CorrectionPromptModel, now: TimeInterval) {
        let previous = state.model
        if previous != model { state.model = model }
        let fraction = model.fraction(at: now)
        if abs(fraction - state.fraction) > 0.002 { state.fraction = fraction }
        if previous.isEditing && !model.isEditing { editor.show(model.phrase) }
        if model.isEditing && (previous.draft != model.draft || !previous.isEditing) {
            editor.highlight(model.changedRanges)
        }
        if previous.draft != model.draft || previous.phase != model.phase {
            let old = state.textHeight
            _ = cardSize
            if old != state.textHeight { place(anchor: anchor, in: area) }
        }
    }

    func show() {
        panel.orderFrontRegardless()
        panel.contentView?.layoutSubtreeIfNeeded()
        let spring = IndicatorTiming.promptOpen
        let motion: Animation = state.reduceMotion
            ? .easeOut(duration: IndicatorTiming.reduced)
            : .spring(response: spring.response, dampingFraction: spring.damping)
        Task { @MainActor [state] in
            try? await Task.sleep(for: .milliseconds(16))
            guard state.outcome == nil else { return }
            withAnimation(motion) { state.progress = 1 }
        }
    }

    private func takeFocus() {
        panel.allowsKey = true
        if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
    }

    func focusEditor(selecting range: NSRange?) {
        takeFocus()
        editor.begin(selecting: range)
        panel.makeFirstResponder(editor.textView)
    }

    func releaseFocus(restore: Bool = true) {
        panel.allowsKey = false
        guard panel.isKeyWindow else { return }
        panel.makeFirstResponder(nil)
        // Ordering out is what returns key status to the app underneath.
        panel.orderOut(nil)
        if restore { panel.orderFrontRegardless() }
    }

    func settle(issue: String?) -> Bool {
        guard waiting else { return false }
        waiting = false
        state.issue = issue
        return true
    }

    func leave(answer: CorrectionAnswer, waiting: Bool, folding: @escaping @MainActor () -> Void = {},
               done: @escaping @MainActor () -> Void) {
        // Absorb the second half of a double-click so it can't reach the editor below.
        panel.closing = true
        let shield = ContinuousClock.now + .seconds(min(0.6, max(0.3, NSEvent.doubleClickInterval)))
        Task { @MainActor [weak panel] in
            try? await Task.sleep(until: shield, clock: .continuous)
            panel?.ignoresMouseEvents = true
        }
        self.waiting = waiting
        editor.lock()
        let reduce = state.reduceMotion
        withAnimation(reduce ? nil : .easeOut(duration: 0.16)) { state.outcome = answer }
        exit = Task { @MainActor [weak self] in
            let limit = ContinuousClock.now + .seconds(4)
            while self?.waiting == true, ContinuousClock.now < limit, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
            self?.waiting = false
            if self?.state.issue != nil {
                try? await Task.sleep(for: .seconds(3))
            } else if answer != .dismissed {
                try? await Task.sleep(for: .milliseconds(700))
            }
            guard !Task.isCancelled, let self else { return }
            let duration = reduce ? IndicatorTiming.reduced : IndicatorTiming.promptClose
            folding()
            withAnimation(reduce ? .easeIn(duration: duration) : .timingCurve(0.5, 0, 0.75, 0.4, duration: duration)) {
                self.state.progress = 0
            }
            try? await Task.sleep(for: .seconds(duration + 0.05))
            guard !Task.isCancelled else { return }
            try? await Task.sleep(until: shield, clock: .continuous)
            guard !Task.isCancelled else { return }
            self.exit = nil
            self.remove()
            done()
        }
    }

    func remove() {
        exit?.cancel()
        exit = nil
        panel.allowsKey = false
        panel.orderOut(nil)
        panel.contentView = nil
    }
}

// MARK: Text

/// One text view serves both reading and editing, so words stay put when
/// the user clicks one to fix it.
@MainActor
final class CorrectionEditor: NSObject, NSTextViewDelegate {
    let scroll = NSScrollView()
    let textView: CorrectionTextView
    var onPick: (NSRange?) -> Void = { _ in }
    var onChange: (String) -> Void = { _ in }
    var onFocus: () -> Void = {}
    private let undo = UndoManager()
    private var attributes: [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        return [.font: CorrectionMetrics.font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
    }

    override init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 300, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        textView = CorrectionTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 20), textContainer: container)
        super.init()
        textView.delegate = self
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.insertionPointColor = .controlAccentColor
        textView.typingAttributes = attributes
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.writingToolsBehavior = .none
        textView.inlinePredictionType = .no
        textView.pick = { [weak self] range in self?.onPick(range) }
        textView.wantsFocus = { [weak self] in self?.onFocus() }
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = textView
        scroll.contentView.drawsBackground = false
    }

    var liveText: String? { textView.isEditable ? textView.string : nil }

    func show(_ text: String) {
        textView.reviewing = true
        textView.isEditable = false
        textView.isSelectable = false
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        textView.typingAttributes = attributes
        undo.removeAllActions()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func begin(selecting range: NSRange?) {
        textView.reviewing = false
        textView.clearHover()
        textView.isSelectable = true
        textView.isEditable = true
        textView.typingAttributes = attributes
        let target = range ?? NSRange(location: (textView.string as NSString).length, length: 0)
        textView.setSelectedRange(target)
        textView.scrollRangeToVisible(target)
    }

    func lock() {
        textView.locked = true
        textView.clearHover()
    }

    func measure(width: CGFloat) -> CGFloat {
        let storage = NSTextStorage(string: textView.string.isEmpty ? " " : textView.string, attributes: attributes)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return max(20, ceil(layout.usedRect(for: container).height))
    }

    func highlight(_ ranges: [NSRange]) {
        guard let layout = textView.layoutManager else { return }
        let length = (textView.string as NSString).length
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        for range in ranges where NSMaxRange(range) <= length {
            layout.addTemporaryAttribute(.backgroundColor,
                                         value: NSColor.systemMint.withAlphaComponent(0.28),
                                         forCharacterRange: range)
        }
    }

    func textDidChange(_ notification: Notification) {
        onChange(textView.string)
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard let replacement = replacementString,
              replacement.rangeOfCharacter(from: .newlines) != nil else { return true }
        let flat = replacement.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
        if !flat.isEmpty { textView.insertText(flat, replacementRange: range) }
        return false
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), #selector(NSResponder.insertTab(_:)),
             #selector(NSResponder.insertBacktab(_:)):
            return true
        default:
            return false
        }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }
}

final class CorrectionTextView: NSTextView {
    var reviewing = true
    var locked = false
    var pick: (NSRange?) -> Void = { _ in }
    var wantsFocus: () -> Void = {}
    private var hovered: NSRange?
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { !reviewing && !locked }
    override var acceptsFirstResponder: Bool { !reviewing && !locked }

    override func mouseDown(with event: NSEvent) {
        guard !locked else { return }
        if reviewing {
            pick(word(at: convert(event.locationInWindow, from: nil)))
        } else {
            wantsFocus()
            super.mouseDown(with: event)
        }
    }

    private func word(at point: NSPoint) -> NSRange? {
        guard let layout = layoutManager, let container = textContainer else { return nil }
        let text = string as NSString
        guard text.length > 0 else { return nil }
        var fraction: CGFloat = 0
        let index = layout.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        let glyph = layout.glyphIndexForCharacter(at: index)
        let line = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        guard line.insetBy(dx: -4, dy: -3).contains(point), index < text.length else { return nil }
        let space: unichar = 32
        var start = index, end = index
        if text.character(at: index) == space { return nil }
        while start > 0, text.character(at: start - 1) != space { start -= 1 }
        while end < text.length, text.character(at: end) != space { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard reviewing else { super.mouseMoved(with: event); return }
        guard !locked else { return }
        let next = word(at: convert(event.locationInWindow, from: nil))
        guard next != hovered else { return }
        clearHover()
        if let next {
            layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.labelColor.withAlphaComponent(0.1),
                                                 forCharacterRange: next)
            hovered = next
        }
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
        super.mouseExited(with: event)
    }

    func clearHover() {
        guard let range = hovered else { return }
        hovered = nil
        if NSMaxRange(range) <= (string as NSString).length {
            layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        }
    }

    // A click in a context menu would look like a click elsewhere and
    // cancel typing at the cursor. Keyboard editing commands still work.
    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override func isAccessibilityElement() -> Bool { !reviewing }
    override func accessibilityLabel() -> String? { "Corrected phrase" }
    override func accessibilityHelp() -> String? { "Type what you said. Press Return to save or Escape to cancel." }
}

private struct CorrectionTextHost: NSViewRepresentable {
    let editor: CorrectionEditor
    func makeNSView(context: Context) -> NSScrollView { editor.scroll }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}

// MARK: Views

private enum CorrectionPalette {
    static func surface(_ scheme: ColorScheme) -> Color { scheme == .light ? .white : Color(white: 0.12) }
    static func doubt(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .orange : .orange.mix(with: .black, by: 0.24)
    }
    static func good(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .mint : .mint.mix(with: .black, by: 0.36)
    }
}

struct CorrectionStageView: View {
    let state: CorrectionState
    let editor: CorrectionEditor

    var body: some View {
        CorrectionEmergence(progress: state.progress, state: state) {
            CorrectionCard(state: state, editor: editor)
        }
        .frame(width: state.canvas.width, height: state.canvas.height, alignment: .topLeading)
        // Offsets follow screen geometry in every language.
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// Grows the surface out of the pill's capsule. Content keeps its final
/// layout and is revealed through the growing outline.
private struct CorrectionEmergence<Content: View>: View, Animatable {
    nonisolated var progress: CGFloat
    let state: CorrectionState
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let reduce = state.reduceMotion
        let p = reduce ? 1 : progress
        let t = min(1, max(0, p))
        let card = state.card
        let pill = state.pill
        let side = state.side
        let rect = CorrectionPromptLayout.morph(from: pill, to: card, side: side, progress: p)
        let start = min(pill.width, pill.height) / 2
        let radius = start + (CorrectionMetrics.radius - start) * t
        let outline = CorrectionOutline(rect: rect, radius: radius, pill: pill, side: side,
                                        tail: state.tail, progress: t)
        let reveal = reduce ? 1 : min(1, max(0, (t - 0.5) / 0.4))
        let fade = reduce ? min(1, max(0, progress)) : min(1, t * 8)
        let scale = t >= 1 ? 1 : max(0.3, min(1, rect.width / max(1, card.width), rect.height / max(1, card.height)))

        ZStack(alignment: .topLeading) {
            outline.fill(CorrectionPalette.surface(scheme))
                .shadow(color: .black.opacity((scheme == .dark ? 0.4 : 0.16) * t), radius: 12, y: 5)
                .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
            outline.stroke(.primary.opacity(contrast == .increased ? 0.66 : 0.2), lineWidth: 1)
            content
                .frame(width: card.width, height: card.height)
                .scaleEffect(scale)
                .opacity(reveal)
                .offset(x: t >= 1 ? card.minX : rect.midX - card.width / 2,
                        y: t >= 1 ? card.minY : rect.midY - card.height / 2)
        }
        .frame(width: state.canvas.width, height: state.canvas.height, alignment: .topLeading)
        .opacity(fade)
    }
}

private struct CorrectionOutline: Shape {
    let rect: CGRect
    let radius: CGFloat
    let pill: CGRect
    let side: CorrectionPromptLayout.Side
    let tail: CGFloat
    let progress: CGFloat

    func path(in _: CGRect) -> Path {
        let r = max(0, min(radius, rect.width / 2, rect.height / 2))
        let body = Path(roundedRect: rect, cornerRadius: r, style: .circular)
        guard progress > 0.02 else { return body }
        let vertical = side == .above || side == .below
        // `along` runs parallel to the shared edge; `out` grows toward the pill.
        let edge: CGFloat, facing: CGFloat, sign: CGFloat
        switch side {
        case .above: (edge, facing, sign) = (rect.maxY, pill.minY, 1)
        case .below: (edge, facing, sign) = (rect.minY, pill.maxY, -1)
        case .right: (edge, facing, sign) = (rect.minX, pill.maxX, -1)
        case .left: (edge, facing, sign) = (rect.maxX, pill.minX, 1)
        }
        func point(_ along: CGFloat, _ out: CGFloat) -> CGPoint {
            vertical ? CGPoint(x: along, y: edge + sign * out) : CGPoint(x: edge + sign * out, y: along)
        }
        let low = vertical ? rect.minX : rect.minY
        let span = vertical ? rect.width : rect.height
        let target = vertical ? pill.midX : pill.midY
        let gap = (facing - edge) * sign
        let sink = min(6, (vertical ? rect.height : rect.width) / 2)

        var extra = Path()
        let pinch: CGFloat = 0.5
        if progress < pinch {
            // A liquid neck holds on to the pill before letting go.
            guard gap > 0 else { return body }
            let strain = progress / pinch
            let half = max(3, min(14, (span - 2 * r) / 2 + r / 2))
            let inset = min(span / 2, half + r * 0.6)
            let center = min(low + span - inset, max(low + inset, target))
            let waist = max(1.2, half * 0.75 * (1 - strain))
            let depth = gap + min(6, min(pill.width, pill.height) / 2)
            let root = min(half, (vertical ? pill.width : pill.height) / 2 - 2)
            let foot = min((vertical ? pill.maxX : pill.maxY) - root, max((vertical ? pill.minX : pill.minY) + root, center))
            let mid = (center + foot) / 2
            extra.move(to: point(center - half, -sink))
            extra.addCurve(to: point(mid - waist, gap / 2),
                           control1: point(center - half * 0.7, 0), control2: point(mid - waist, gap * 0.2))
            extra.addCurve(to: point(foot - root, depth),
                           control1: point(mid - waist, gap * 0.8), control2: point(foot - root * 0.7, gap))
            extra.addLine(to: point(foot + root, depth))
            extra.addCurve(to: point(mid + waist, gap / 2),
                           control1: point(foot + root * 0.7, gap), control2: point(mid + waist, gap * 0.8))
            extra.addCurve(to: point(center + half, -sink),
                           control1: point(mid + waist, gap * 0.2), control2: point(center + half * 0.7, 0))
            extra.closeSubpath()
        } else {
            let grow = (progress - pinch) / (1 - pinch)
            let depth = 7 * grow, half: CGFloat = 12
            guard depth > 0.5 else { return body }
            let inset = min(span / 2, CorrectionPromptLayout.tailInset)
            let center = progress >= 1 ? low + tail : min(low + span - inset, max(low + inset, target))
            extra.move(to: point(center - half, -sink))
            extra.addLine(to: point(center - half, 0))
            extra.addCurve(to: point(center, depth),
                           control1: point(center - half * 0.5, 0), control2: point(center - 3.5, depth))
            extra.addCurve(to: point(center + half, 0),
                           control1: point(center + 3.5, depth), control2: point(center + half * 0.5, 0))
            extra.addLine(to: point(center + half, -sink))
            extra.closeSubpath()
        }
        return body.union(extra)
    }
}

private struct CorrectionCard: View {
    let state: CorrectionState
    let editor: CorrectionEditor
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var model: CorrectionPromptModel { state.model }
    private var editing: Bool { model.isEditing }
    private var settled: Bool { state.outcome != nil && state.outcome != .dismissed }
    private var result: (icon: String, title: String, tint: Color) {
        if let issue = state.issue { return ("exclamationmark.circle.fill", issue, CorrectionPalette.doubt(scheme)) }
        if state.outcome == .discarded { return ("trash.circle.fill", "Discarded", .secondary) }
        return ("checkmark.circle.fill", isCorrected ? "Correction saved" : "Got it", CorrectionPalette.good(scheme))
    }
    private var isCorrected: Bool {
        if case .corrected = state.outcome { return true }
        return false
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: CorrectionMetrics.spacing) {
                header.frame(height: CorrectionMetrics.header)
                field
                footer.frame(height: CorrectionMetrics.footer)
            }
            .padding(CorrectionMetrics.padding)
            .opacity(settled ? 0 : 1)
            .accessibilityHidden(settled)

            if settled {
                HStack(spacing: 8) {
                    Image(systemName: result.icon)
                        .font(.title2)
                        .foregroundStyle(result.tint)
                    Text(result.title)
                        .font(state.issue == nil ? .title3.weight(.medium) : .body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, CorrectionMetrics.padding)
                .accessibilityElement(children: .combine)
                .transition(state.reduceMotion ? .identity : .scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Check phrase")
        .accessibilityAction(.escape) { state.perform(.escape) }
    }

    private var header: some View {
        HStack(spacing: 8) {
            // Echoes the bar inside the pill.
            Capsule()
                .fill(Color.accentColor)
                .frame(width: 14, height: 3)
                .accessibilityHidden(true)
            Text(editing ? "What did you say?" : "Is this right?")
                .font(DesktopStyle.fieldLabel)
                .foregroundStyle(contrast == .increased ? .primary : .secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if !editing {
                countdown
                Button { state.perform(.dismiss) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                        .modifier(DesktopActionAppearance())
                }
                .buttonStyle(.plain)
                .padding(.trailing, -5)
                .accessibilityLabel("Dismiss")
                .accessibilityHint("Keeps the phrase without teaching LipSync.")
                .help("Keep the phrase and close")
            }
        }
    }

    private var field: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let strong = contrast == .increased
        return CorrectionTextHost(editor: editor)
            .frame(height: state.textHeight)
            .accessibilityHidden(!editing)
            .padding(.horizontal, CorrectionMetrics.fieldInsetX)
            .padding(.vertical, CorrectionMetrics.fieldInsetY)
            .background {
                shape.fill(editing ? Color.accentColor.opacity(scheme == .dark ? 0.12 : 0.06)
                                   : Color.primary.opacity(scheme == .dark ? 0.07 : 0.04))
                    .contentShape(shape)
                    .onTapGesture { if !editing { state.perform(.edit(nil)) } }
            }
            .overlay {
                shape.strokeBorder(editing ? Color.accentColor.opacity(state.focused ? 0.8 : 0.4)
                                           : Color.primary.opacity(strong ? 0.45 : 0.06),
                                   lineWidth: editing ? 1.5 : DesktopStyle.borderWidth)
                    .allowsHitTesting(false)
            }
            .overlay {
                if !editing {
                    Color.clear
                        .allowsHitTesting(false)
                        .accessibilityElement()
                        .accessibilityLabel(model.phrase)
                        .accessibilityAddTraits(.isStaticText)
                        .accessibilityAction(named: "Edit") { state.perform(.edit(nil)) }
                }
            }
            .help(editing ? "" : "Click a word to fix it")
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: DesktopStyle.actionSpacing) {
            if editing {
                Group {
                    switch model.problem {
                    case .empty: Text("Type what you said")
                    case .tooLong: Text("Too long to save").foregroundStyle(CorrectionPalette.doubt(scheme))
                    case nil: Text(model.hasChanges ? "LipSync will learn from this" : "Fix any misread words")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                Spacer(minLength: 0)
                Button { state.perform(.escape) } label: {
                    CorrectionButtonLabel(title: "Cancel", keys: "esc")
                }
                .buttonStyle(CorrectionButtonStyle(kind: .quiet))
                .accessibilityLabel("Cancel editing")
                Button { state.perform(.submit) } label: {
                    CorrectionButtonLabel(title: model.hasChanges ? "Save" : "Looks right", keys: "↩")
                }
                .buttonStyle(CorrectionButtonStyle(kind: .primary))
                .disabled(model.problem != nil)
                .accessibilityLabel(model.hasChanges ? "Save correction" : "Confirm phrase")
            } else {
                Button { state.perform(.discard) } label: {
                    CorrectionButtonLabel(title: "Discard", keys: state.shortcuts[.discard]?.label)
                }
                .buttonStyle(CorrectionButtonStyle(kind: .quiet))
                .padding(.leading, -10)
                .accessibilityLabel("Discard phrase")
                .accessibilityHint(hint("Removes this phrase without teaching LipSync.", .discard))
                .help("Remove this phrase without teaching LipSync")
                Spacer(minLength: 0)
                Button { state.perform(.edit(nil)) } label: {
                    CorrectionButtonLabel(title: "Edit", keys: state.shortcuts[.edit]?.label)
                }
                .buttonStyle(CorrectionButtonStyle(kind: .secondary))
                .accessibilityLabel("Edit phrase")
                .accessibilityHint(hint("Fix what LipSync read.", .edit))
                Button { state.perform(.confirm) } label: {
                    CorrectionButtonLabel(title: "Yes", icon: "checkmark", keys: state.shortcuts[.confirm]?.label)
                }
                .buttonStyle(CorrectionButtonStyle(kind: .primary))
                .accessibilityLabel("Yes, that’s right")
                .accessibilityHint(hint("Confirms this phrase.", .confirm))
            }
        }
    }

    private func hint(_ text: String, _ command: CorrectionCommand) -> String {
        guard let shortcut = state.shortcuts[command] else { return text }
        return "\(text) Shortcut: \(shortcut.spoken)."
    }

    private var countdown: some View {
        // With Reduce Motion the ring steps down once a second.
        let shown = state.reduceMotion
            ? (state.fraction * model.lifetime).rounded(.up) / model.lifetime
            : state.fraction
        return ZStack {
            Circle().stroke(.primary.opacity(0.1), lineWidth: 2)
            Circle().trim(from: 0, to: min(1, shown))
                .stroke(.primary.opacity(model.hovering ? 0.25 : 0.45),
                        style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 12, height: 12)
        .padding(.trailing, 2)
        .help("Keeps the phrase and closes if ignored")
        .accessibilityHidden(true)
    }
}

private struct CorrectionButtonLabel: View {
    let title: String
    var icon: String? = nil
    let keys: String?

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon).font(.caption.weight(.bold))
            }
            Text(title).font(DesktopStyle.fieldLabel)
            if let keys {
                Text(keys)
                    .font(.system(size: 11, weight: .medium))
                    .opacity(0.62)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }
}

private struct CorrectionButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, quiet }
    let kind: Kind

    func makeBody(configuration: Configuration) -> some View {
        Face(kind: kind, configuration: configuration)
    }

    private struct Face: View {
        let kind: Kind
        let configuration: Configuration
        @Environment(\.colorScheme) private var scheme
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            let shape = Capsule(style: .circular)
            let pressed = configuration.isPressed
            let strong = contrast == .increased
            let fill: Color = switch kind {
            case .primary: Color.blue.mix(with: .black, by: pressed ? 0.32 : hovered ? 0.22 : 0.14)
            case .secondary: .primary.opacity((strong ? 0.16 : 0.08) + (pressed ? 0.1 : hovered ? 0.05 : 0))
            case .quiet: .primary.opacity(pressed ? 0.12 : hovered ? 0.06 : 0)
            }
            let ink: Color = switch kind {
            case .primary: .white
            case .secondary: .primary
            case .quiet: hovered || strong ? .primary : .secondary
            }
            configuration.label
                .foregroundStyle(ink)
                .padding(.horizontal, kind == .quiet ? 10 : 13)
                .frame(height: CorrectionMetrics.footer)
                .background(fill, in: shape)
                .contentShape(shape)
                .opacity(enabled ? 1 : 0.4)
                .scaleEffect(pressed && !reduceMotion ? 0.97 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                .onHover { hovered = $0 }
        }
    }
}
