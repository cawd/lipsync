import AppKit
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

@MainActor
final class FloatingIndicator: NSPanel {
    private let viewer: Viewer
    private let host: IndicatorHost
    private var placement = IndicatorPlacement.bottomRight
    private var active = false
    private let toggleReading: () -> Void
    private let openViewer: () -> Void
    private var press: (cursor: NSPoint, phase: ReadingSession.Phase)?
    private var dragging = false

    init(viewer: Viewer, toggle: @escaping () -> Void, open: @escaping () -> Void) {
        self.viewer = viewer
        toggleReading = toggle
        openViewer = open
        host = IndicatorHost(rootView: IndicatorPill(viewer: viewer, vertical: false, toggle: toggle, open: open))
        super.init(contentRect: NSRect(x: 0, y: 0, width: 52, height: 19),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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
        host.sizingOptions = []
        contentView = host
        NotificationCenter.default.addObserver(self, selector: #selector(restorePosition(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        followActivity()
    }

    func show() {
        restorePosition()
        orderFrontRegardless()
    }

    /// Where the pill rests, even while it is still shrinking after a reading.
    var restingFrame: NSRect {
        guard press == nil, let area = screen?.visibleFrame else { return frame }
        return placement.frame(in: area, active: false)
    }

    @objc private func restorePosition(_ notification: Notification? = nil) {
        let defaults = UserDefaults.standard
        let id = defaults.string(forKey: "indicatorDisplay")
        guard let display = NSScreen.screens.first(where: { $0.indicatorID == id }) ?? NSScreen.main else { return }
        let key = "indicatorPosition.\(display.indicatorID)"
        let saved = defaults.array(forKey: key) as? [Double]
        let target = IndicatorPlacement.restore(saved, in: display.visibleFrame)
        if let saved, saved != target.savedPosition { defaults.set(target.savedPosition, forKey: key) }
        move(to: target, on: display)
    }

    private func move(to target: IndicatorPlacement, on display: NSScreen) {
        if placement.vertical != target.vertical {
            host.rootView = IndicatorPill(viewer: viewer, vertical: target.vertical, toggle: toggleReading, open: openViewer)
        }
        placement = target
        setFrame(target.frame(in: display.visibleFrame, active: active), display: true)
    }

    private func followActivity() {
        let phase = withObservationTracking {
            viewer.reading.phase
        } onChange: { [weak self] in
            Task { @MainActor in self?.followActivity() }
        }
        let expanded = phase == .recording || phase == .finishing || phase == .decoding
        guard active != expanded else { return }
        active = expanded
        guard isVisible, press == nil, let area = screen?.visibleFrame else { return }
        let target = placement.frame(in: area, active: active)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            setFrame(target, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                animator().setFrame(target, display: true)
            }
        }
    }

    // Handle the left button before SwiftUI starts tracking a click. Right
    // and Control-click still use the native context menu and VoiceOver
    // activates the SwiftUI button directly.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown where !event.modifierFlags.contains(.control):
            CursorInsertion.indicatorMouseDown()
            press = (NSEvent.mouseLocation, viewer.reading.phase)
            dragging = false
        case .leftMouseDragged, .leftMouseUp:
            guard let press else { super.sendEvent(event); return }
            let cursor = NSEvent.mouseLocation
            let dx = cursor.x - press.cursor.x, dy = cursor.y - press.cursor.y
            dragging = dragging || hypot(dx, dy) >= 4
            if event.type == .leftMouseUp { self.press = nil }
            guard dragging else {
                guard event.type == .leftMouseUp else { return }
                if let screen { move(to: placement, on: screen) }
                if press.phase == viewer.reading.phase { toggleReading() }
                return
            }
            let display = NSScreen.screens.first { $0.frame.contains(cursor) } ?? screen ?? NSScreen.main
            guard let display else { return }
            let snap = IndicatorPlacement.nearest(to: cursor, in: display.visibleFrame,
                                                  magnetic: !event.modifierFlags.contains(.option))
            // Preview the exact drop position near the perimeter. Across the
            // middle of a display the panel follows the pointer freely.
            if event.type == .leftMouseDragged {
                if display.visibleFrame.insetBy(dx: 48, dy: 48).contains(cursor) {
                    setFrameOrigin(NSPoint(x: cursor.x - frame.width / 2, y: cursor.y - frame.height / 2))
                } else {
                    move(to: snap, on: display)
                }
                return
            }
            UserDefaults.standard.set(display.indicatorID, forKey: "indicatorDisplay")
            UserDefaults.standard.set(snap.savedPosition, forKey: "indicatorPosition.\(display.indicatorID)")
            move(to: snap, on: display)
        default:
            super.sendEvent(event)
        }
    }
}

private final class IndicatorHost: NSHostingView<IndicatorPill> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
