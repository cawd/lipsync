import AppKit
import SwiftUI

/// The app icon, ready to be dragged into a System Settings list.
struct AppDragIcon: View {
    let access: TypingAccess
    let size: CGFloat
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SetupIcon(size: size)
            .shadow(color: .black.opacity(hovered && !access.dragging ? 0.22 : 0.12),
                    radius: hovered ? 16 : 10, y: hovered ? 8 : 5)
            .saturation(access.dragging ? 0 : 1)
            .opacity(access.dragging ? 0.3 : 1)
            .scaleEffect(hovered && !access.dragging && !reduceMotion ? 1.05 : 1)
            .animation(reduceMotion ? SetupMotion.fade : .spring(response: 0.3, dampingFraction: 0.8), value: hovered)
            .animation(.easeOut(duration: 0.2), value: access.dragging)
            .overlay {
                if let payload = access.payload {
                    AppDragSource(payload: payload, size: size, hover: { hovered = $0 },
                                  dragging: access.setDragging, fallback: access.revealApp)
                }
            }
    }
}

private struct AppDragSource: NSViewRepresentable {
    let payload: URL
    let size: CGFloat
    let hover: (Bool) -> Void
    let dragging: (Bool) -> Void
    let fallback: () -> Void

    func makeNSView(context: Context) -> AppDragView { AppDragView() }
    func updateNSView(_ view: AppDragView, context: Context) {
        view.payload = payload
        view.size = size
        view.hover = hover
        view.dragging = dragging
        view.fallback = fallback
    }
}

final class AppDragView: NSView, NSDraggingSource {
    var payload: URL?
    var size: CGFloat = 96
    var hover: (Bool) -> Void = { _ in }
    var dragging: (Bool) -> Void = { _ in }
    var fallback: () -> Void = {}
    private var pressed: NSPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate,
                                                              .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        let name = PairingChannel.current.appName
        setAccessibilityLabel("\(name) icon")
        setAccessibilityHelp("Drag into the list in System Settings, or press to show \(name) in Finder")
    }
    required init?(coder: NSCoder) { nil }

    // System Settings is usually the active app when the drag starts.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func accessibilityPerformPress() -> Bool { fallback(); return true }

    override func cursorUpdate(with event: NSEvent) { NSCursor.openHand.set() }
    override func mouseEntered(with event: NSEvent) { hover(true); NSCursor.openHand.set() }
    override func mouseExited(with event: NSEvent) { hover(false); NSCursor.arrow.set() }

    override func mouseDown(with event: NSEvent) {
        pressed = event.locationInWindow
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        pressed = nil
        NSCursor.openHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressed, hypot(event.locationInWindow.x - pressed.x, event.locationInWindow.y - pressed.y) > 3,
              let item = item() else { return }
        self.pressed = nil
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }

    func item() -> NSDraggingItem? {
        guard let payload else { return nil }
        let item = NSDraggingItem(pasteboardWriter: SettingsDock.writer(for: payload))
        // The system icon image carries transparent margins around its tile.
        let side = size * 1.24
        item.setDraggingFrame(NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side),
                              contents: NSApp.applicationIconImage)
        return item
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? SettingsDock.operations : []
    }
    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) { dragging(true) }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragging(false)
        hover(false)
    }
}
