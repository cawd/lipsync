import AppKit
@preconcurrency import ApplicationServices
import SwiftUI
import QuartzCore

private extension NSScreen {
    var indicatorID: String {
        guard let id = deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID else { return localizedName }
        let serial = CGDisplaySerialNumber(id)
        if serial == 0 { return "screen-\(id)" }
        return "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(serial)"
    }
}

extension IndicatorDisplay {
    /// Connected displays, primary first.
    @MainActor static var connected: [IndicatorDisplay] {
        var seen = Set<String>()
        return NSScreen.screens.enumerated().map { index, screen in
            var id = screen.indicatorID
            // Some identical monitors report the same serial number.
            if !seen.insert(id).inserted { id += "-\(index)" }
            return IndicatorDisplay(id: id, frame: screen.frame, visibleFrame: screen.visibleFrame)
        }
    }
}

/// Finds the window the user is working in. Only its bounds are read.
@MainActor
enum FocusedWindow {
    static func frame() -> CGRect? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              let primary = NSScreen.screens.first else { return nil }
        let pid = front.processIdentifier
        if pid == getpid() {
            let own = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 } + NSApp.orderedWindows
            return own.first { $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain }?.frame
        }
        let height = primary.frame.height
        if CursorInsertion.authorized(for: front.bundleIdentifier) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            if let raw = value(kAXFocusedWindowAttribute, of: app), CFGetTypeID(raw) == AXUIElementGetTypeID() {
                let window = raw as! AXUIElement
                AXUIElementSetMessagingTimeout(window, 0.1)
                // The Finder desktop spans every display as a focused scroll area.
                if value(kAXRoleAttribute, of: window) as? String == kAXScrollAreaRole { return nil }
                if let rect = bounds(of: window), IndicatorDisplay.isUsable(rect) {
                    return IndicatorDisplay.flipped(rect, primaryHeight: height)
                }
            }
        }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return IndicatorDisplay.frontWindow(of: pid, in: list as? [[String: Any]] ?? [], primaryHeight: height)
    }

    private static func value(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var raw: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success ? raw : nil
    }

    private static func bounds(of window: AXUIElement) -> CGRect? {
        guard let p = value(kAXPositionAttribute, of: window), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = value(kAXSizeAttribute, of: window), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

@MainActor
final class FloatingIndicator: NSPanel {
    private let source: any IndicatorSource
    private let state = IndicatorState()
    private let host: IndicatorHost
    private let positions: IndicatorPositions
    private var placement = IndicatorPlacement.standard
    private var home = IndicatorHome()
    /// A prompt asked where the hidden pill will appear.
    private var reserved = false
    private var presence = IndicatorPresence()
    private(set) var motion = IndicatorMotion()
    private let toggleReading: () -> Void
    private let openViewer: () -> Void
    private var press: (cursor: NSPoint, phase: ReadingSession.Phase, mode: IndicatorMode)?
    private var dragging = false
    private var clock: CADisplayLink?
    private var lastStep: CFTimeInterval = 0
    private var expiry: Timer?
    private var losing: Task<Void, Never>?
    /// Called when the resting place changes, so an open prompt can follow.
    var onMove: (NSRect) -> Void = { _ in }

    private var session: ReadingSession { source.reading }
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(source: any IndicatorSource, defaults: UserDefaults = .standard,
         toggle: @escaping () -> Void, open: @escaping () -> Void) {
        self.source = source
        positions = IndicatorPositions(defaults: defaults)
        toggleReading = toggle
        openViewer = open
        presence.enabled = false
        let relay = Relay()
        host = IndicatorHost(rootView: IndicatorPill(source: source, state: state,
                                                     activate: { relay.activate() }, open: open))
        super.init(contentRect: NSRect(x: 0, y: 0, width: 48, height: 120),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        relay.activate = { [weak self] in self?.activate() }
        title = "LipSync"
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        canHide = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        host.sizingOptions = []
        host.safeAreaRegions = []
        contentView = host
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Compile the shader before the first reading needs it.
        _ = PillSwarmRenderer.shared
        session.onNotice = { [weak self] text, problem in
            self?.post(IndicatorNotice(text: text, kind: problem ? .problem : .hint))
        }
        followActivity()
    }

    private final class Relay { var activate: () -> Void = {} }

    var mode: IndicatorMode { presence.mode }

    /// Lets the pill appear when there is something to show.
    func show() {
        guard !presence.enabled else { return }
        presence.enabled = true
        refresh()
    }

    func hide() {
        presence.enabled = false
        presence.clearNotice()
        press = nil
        dragging = false
        reserved = false
        motion.reset()
        state.mode = .hidden
        schedule()
        conceal()
    }

    override func close() {
        hide()
        super.close()
    }

    /// Where the pill rests beside a prompt, or nil while it may not appear.
    var restingFrame: NSRect? {
        guard presence.enabled else { return nil }
        if !motion.target.isVisible && !reserved {
            chooseDisplay()
            // The prompt attaches in this same turn, if it opens at all.
            reserved = true
            Task { @MainActor [weak self] in self?.reserved = false }
        }
        return home.current == nil ? nil : anchor
    }

    private var anchor: NSRect {
        guard frame.origin != state.canvas.origin else { return motion.anchor }
        let size = motion.anchor.size
        return NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// The prompt holds the pill on screen until its card folds back in.
    func setLearning(_ open: Bool) {
        guard presence.learning != open else { return }
        syncReading()
        if !open { reserved = false }
        presence.setLearning(open, at: Self.now)
        if open { state.warning = session.insertionIssue != nil }
        refresh(after: open ? 0 : IndicatorTiming.handoff)
    }

    /// Briefly shows that a reading couldn't start without a face.
    /// Returns false when the caller should open the window.
    func showMissingFace() -> Bool {
        syncReading()
        guard presence.seek(at: Self.now) else { return false }
        refresh()
        guard isVisible else {
            presence.clearNotice()
            refresh()
            return false
        }
        tint(true)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "Face your iPhone", .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
        return true
    }

    private func post(_ notice: IndicatorNotice) {
        syncReading()
        presence.post(notice, at: Self.now)
        // A prompt for the same phrase opens in this same turn.
        Task { @MainActor [weak self] in self?.refresh() }
    }

    @objc private func displaysChanged(_ notification: Notification) {
        // A hidden pill chooses again when it next appears.
        guard isVisible || reserved else { return }
        press = nil
        dragging = false
        restorePosition()
    }

    /// Keeps the pill on its display, or finds another if that one is gone.
    private func restorePosition() {
        let displays = IndicatorDisplay.connected
        guard let display = home.revalidate(in: displays, window: FocusedWindow.frame,
                                            pointer: { NSEvent.mouseLocation }) else { return }
        move(to: positions.placement(on: display), on: display)
    }

    private func chooseDisplay() {
        let previous = home.current?.id
        guard let display = home.choose(in: IndicatorDisplay.connected, window: FocusedWindow.frame,
                                        pointer: { NSEvent.mouseLocation }) else { return }
        // Open afresh on another display instead of jumping there mid-motion.
        if isVisible && previous != display.id {
            stopClock()
            motion.reset()
        }
        move(to: positions.placement(on: display), on: display)
    }

    private func move(to target: IndicatorPlacement, on display: IndicatorDisplay) {
        placement = target
        home.settle(on: display)
        motion.place(target, in: display.visibleFrame)
        render(exact: true)
        // AppKit may have shifted the window when a display went away.
        if frame != state.canvas { setFrame(state.canvas, display: false) }
        onMove(anchor)
    }

    private func followActivity() {
        withObservationTracking {
            _ = session.phase
            _ = session.generation
        } onChange: { [weak self] in
            Task { @MainActor in self?.followActivity() }
        }
        syncReading()
        refresh()
        followFace()
    }

    private func followFace() {
        if presence.seeking {
            if session.phase != .ready {
                presence.clearNotice()
                refresh()
            } else if session.generation != nil {
                presence.found(at: Self.now)
                tint(false)
            } else {
                tint(true)
            }
            return
        }
        let missing = session.phase == .recording && session.generation == nil
        if missing {
            guard losing == nil, motion.isLost == false else { return }
            losing = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(IndicatorTiming.lostDelay))
                guard !Task.isCancelled, let self else { return }
                self.losing = nil
                self.tint(true)
            }
        } else {
            losing?.cancel()
            losing = nil
            // A reading that ends without a face leaves in the same color.
            if presence.reading { tint(false) }
        }
    }

    private func tint(_ lost: Bool) {
        guard motion.target.isVisible, motion.isLost != lost else { return }
        motion.setLost(lost)
        render()
        startClock()
    }

    private func syncReading() {
        let phase = session.phase
        presence.setReading(phase == .recording || phase == .finishing || phase == .decoding)
        if state.listening != (phase == .recording) { state.listening = phase == .recording }
    }

    private func refresh(after wait: TimeInterval = 0) {
        let next = presence.mode
        schedule()
        guard next != motion.target else { return }
        if next.isVisible {
            let fromPill = press != nil || session.indicatorStarted
            if !reserved && IndicatorHome.chooses(from: motion.target, to: next, fromPill: fromPill) {
                chooseDisplay()
            } else if home.current == nil {
                chooseDisplay()
            }
            reserved = false
            guard home.current != nil else { return }
        }
        if motion.isSettled { motion.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        var size: CGSize?
        if case .notice(let notice) = next {
            let measured = IndicatorNoticeLayout.size(for: notice.text)
            size = measured
            state.notice = notice
            state.noticeSize = measured
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
                .announcement: notice.text, .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
        }
        state.mode = next
        motion.show(next, notice: size, after: wait)
        if next.isVisible {
            render()
            if !isVisible { orderFrontRegardless() }
        }
        startClock()
    }

    private func schedule() {
        expiry?.invalidate()
        expiry = nil
        guard presence.expiry != nil || presence.notice != nil && !presence.learning else {
            presence.hold(false, at: Self.now)
            return
        }
        // Polling also notices a pointer that was already resting here.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        expiry = timer
    }

    private func poll() {
        let now = Self.now
        presence.hold(press != nil || screenRect.contains(NSEvent.mouseLocation), at: now)
        presence.tick(at: now)
        if presence.mode != motion.target { refresh() }
    }

    private var screenRect: NSRect {
        motion.frame.rect.offsetBy(dx: frame.minX - state.canvas.minX, dy: frame.minY - state.canvas.minY)
    }

    // MARK: Motion

    private func startClock() {
        guard clock == nil, !motion.isSettled else { return }
        let link = host.displayLink(target: self, selector: #selector(advanceMotion(_:)))
        link.add(to: .main, forMode: .common)
        clock = link
        lastStep = CACurrentMediaTime()
    }

    @objc private func advanceMotion(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        motion.advance(min(0.05, now - lastStep))
        lastStep = now
        if motion.isHidden { return conceal() }
        render(exact: motion.isSettled && !(dragging && press != nil))
        if motion.isSettled { stopClock() }
    }

    private func stopClock() {
        clock?.invalidate()
        clock = nil
    }

    private func conceal() {
        stopClock()
        press = nil
        dragging = false
        state.frame = motion.frame
        state.showsSwarm = false
        state.hovering = false
        state.notice = nil
        orderOut(nil)
    }

    private func render(exact: Bool = false) {
        let wanted = motion.canvas
        // Grow at once and shrink only at rest, so the window holds still mid-motion.
        let canvas = exact || state.canvas.isEmpty ? wanted : state.canvas.union(wanted)
        if state.vertical != placement.vertical { state.vertical = placement.vertical }
        let current = motion.frame
        let swarm = current.swarm > 0 || motion.target == .reading || motion.target == .seeking
        if state.showsSwarm != swarm { state.showsSwarm = swarm }
        state.frame = current
        if state.canvas != canvas {
            let free = dragging && press != nil && !exact
            state.canvas = canvas
            if free {
                setFrame(NSRect(x: frame.midX - canvas.width / 2, y: frame.midY - canvas.height / 2,
                                width: canvas.width, height: canvas.height), display: false)
            } else {
                setFrame(canvas, display: false)
            }
            host.layoutSubtreeIfNeeded()
        }
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    // MARK: Pointer

    private func activate() {
        switch presence.mode {
        case .hidden: break
        case .reading, .learning: toggleReading()
        case .notice, .seeking:
            presence.clearNotice()
            refresh()
            openViewer()
        }
    }

    // Handle the left button before SwiftUI starts tracking a click. Right
    // and Control-click still use the native context menu and VoiceOver
    // activates the SwiftUI button directly.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved, .mouseEntered, .mouseExited:
            let inside = event.type != .mouseExited && screenRect.contains(NSEvent.mouseLocation)
            if state.hovering != inside { state.hovering = inside }
            super.sendEvent(event)
        case .leftMouseDown where !event.modifierFlags.contains(.control):
            CursorInsertion.indicatorMouseDown()
            press = (NSEvent.mouseLocation, session.phase, presence.mode)
            dragging = false
        case .leftMouseDragged, .leftMouseUp:
            guard let press else { super.sendEvent(event); return }
            let cursor = NSEvent.mouseLocation
            let dx = cursor.x - press.cursor.x, dy = cursor.y - press.cursor.y
            dragging = dragging || hypot(dx, dy) >= 4
            if event.type == .leftMouseUp { self.press = nil }
            guard dragging else {
                guard event.type == .leftMouseUp else { return }
                if press.phase == session.phase && press.mode == presence.mode { activate() }
                return
            }
            guard let display = IndicatorDisplay.containing(cursor, in: IndicatorDisplay.connected)
                    ?? home.current else { return }
            let snap = IndicatorPlacement.nearest(to: cursor, in: display.visibleFrame,
                                                  magnetic: !event.modifierFlags.contains(.option))
            // Preview the exact drop position near the perimeter. Across the
            // middle of a display the panel follows the pointer freely.
            if event.type == .leftMouseDragged {
                if display.visibleFrame.insetBy(dx: 48, dy: 48).contains(cursor) {
                    setFrameOrigin(NSPoint(x: cursor.x - frame.width / 2, y: cursor.y - frame.height / 2))
                    onMove(anchor)
                } else {
                    move(to: snap, on: display)
                }
                return
            }
            dragging = false
            positions.save(snap, on: display)
            move(to: snap, on: display)
        default:
            super.sendEvent(event)
        }
    }
}

private final class IndicatorHost: NSHostingView<IndicatorPill> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self && area.userInfo?["pill"] != nil {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: ["pill": true]))
    }
}
