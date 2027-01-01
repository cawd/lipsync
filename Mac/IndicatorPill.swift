import MetalKit
import SwiftUI

struct IndicatorPill: View {
    let viewer: Viewer
    let vertical: Bool
    let toggle: () -> Void
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false
    @State private var inserted = false

    var body: some View {
        let session = viewer.reading
        let reading = session.phase == .recording
        let active = reading || session.phase == .finishing || session.phase == .decoding
        let base: Color = scheme == .light ? .white : (active ? .black : Color(white: 0.12))
        let pill = Capsule(style: .circular)
        Button(action: toggle) {
            ZStack {
                pill.fill(base)
                    .shadow(color: .black.opacity(0.16), radius: 1.5, y: 1)
                if active, let renderer = PillSwarmRenderer.shared {
                    LiveSwarm(viewer: viewer, renderer: renderer, vertical: vertical, reading: reading)
                        .padding(vertical ? .vertical : .horizontal, 5)
                        .padding(vertical ? .horizontal : .vertical, 2)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                } else {
                    pill.fill(active ? Color.primary : accent)
                        .frame(width: vertical ? 2 : 18, height: vertical ? 18 : 2)
                        .transition(.opacity)
                }
                pill.strokeBorder(.primary.opacity(contrast == .increased ? 0.66 : hovering ? 0.45 : 0.24))
            }
            .padding(2)
            .contentShape(pill)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: active)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if session.canDiscard {
                Button("Discard Reading", role: .destructive) { session.discardReading() }
                Divider()
            }
            Button("Open LipSync", action: open)
            Divider()
            Button("Quit LipSync") { NSApp.terminate(nil) }
        }
        .onAppear { _ = PillSwarmRenderer.shared }
        .task(id: session.insertedCount) {
            guard session.insertedCount > 0, session.phase == .ready || !session.selfImprovement else { return }
            inserted = true
            try? await Task.sleep(for: .milliseconds(1200))
            if !Task.isCancelled { inserted = false }
        }
        .onChange(of: session.phase) { if session.phase != .ready { inserted = false } }
        .onHover { hovering = $0 }
        .accessibilityLabel(actionTitle)
        .accessibilityValue(status)
        .accessibilityAction(named: "Open LipSync", open)
        .accessibilityActions {
            if session.canDiscard { Button("Discard Reading") { session.discardReading() } }
        }
        .help("\(actionTitle) · \(status)\nRight-click for LipSync or drag to an edge.")
    }

    private var actionTitle: String {
        let session = viewer.reading
        if session.canStart { return "Start Reading" }
        if session.phase == .recording && session.indicatorStarted { return "Stop Reading" }
        switch session.phase {
        case .recording, .finishing, .decoding: return "LipSync"
        default: return "Open LipSync"
        }
    }

    private var accent: Color {
        if viewer.reading.insertionIssue != nil {
            return scheme == .dark ? .orange : .orange.mix(with: .black, by: 0.24)
        }
        if viewer.reading.review != nil { return .accentColor }
        if inserted { return scheme == .dark ? .mint : .mint.mix(with: .black, by: 0.36) }
        if contrast == .increased || hovering { return .primary }
        if viewer.reading.canStart { return .primary.opacity(0.84) }
        return .primary.opacity(viewer.link == .connected ? 0.64 : 0.48)
    }

    private var status: String {
        if viewer.phonePaused { return "Connect your iPhone" }
        if inserted { return "Text inserted" }
        if let issue = viewer.reading.insertionIssue { return issue }
        if viewer.reading.review != nil { return "Check the last phrase" }
        switch viewer.link {
        case .disconnected: return "Connect your iPhone"
        case .waitingForApp: return "Open LipSync on your iPhone"
        case .waitingForConnect: return viewer.findsNearby && viewer.nearby ? "Open LipSync on your iPhone" : "Tap Connect to Mac on your iPhone"
        case .error(let message): return message
        case .connected: break
        }
        switch viewer.reading.phase {
        case .off: return "Ready to pair"
        case .preparing, .connecting: return "Connecting"
        case .pairing: return "Check the pairing code"
        case .ready: return viewer.reading.canStart ? "Ready" : "Face your iPhone"
        case .recording: return "Reading"
        case .finishing, .decoding: return "Transcribing"
        }
    }
}

/// Only the active pill observes the incoming mesh. Drop the Metal view at rest.
private struct LiveSwarm: View {
    let viewer: Viewer
    let renderer: PillSwarmRenderer
    let vertical: Bool
    let reading: Bool
    @State private var motion = LipMotion()

    var body: some View {
        SwarmCanvas(renderer: renderer, vertical: vertical, response: reading ? (viewer.compactMotion ?? motion.response) : .init(),
                    reading: reading)
            .onChange(of: reading ? viewer.frame.timestamp : nil, initial: true) {
                if reading { motion.update(viewer.frame) }
            }
    }
}

private struct SwarmCanvas: NSViewRepresentable {
    let renderer: PillSwarmRenderer
    let vertical: Bool
    let response: LipMotion.Response
    let reading: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> Surface {
        let surface = Surface(frame: .zero, device: renderer.device)
        surface.renderer = renderer
        surface.preferredFramesPerSecond = 30
        surface.layer?.isOpaque = false
        surface.clearColor = MTLClearColorMake(0, 0, 0, 0)
        return surface
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.vertical = vertical
        view.lightBackground = scheme == .light
        view.target = SIMD4(Float(response.activity), reading ? 1 : 0, response.opening, response.lateral)
        if view.isPaused != reduceMotion {
            view.isPaused = reduceMotion
            view.enableSetNeedsDisplay = reduceMotion
        }
        if reduceMotion { view.needsDisplay = true }
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.isPaused = true }

    final class Surface: MTKView {
        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        var renderer: PillSwarmRenderer?
        var target = SIMD4<Float>.zero
        var vertical = false
        var lightBackground = false
        private var lastDraw = CACurrentMediaTime()

        override func draw(_ rect: NSRect) {
            guard let renderer, let drawable = currentDrawable, let pass = currentRenderPassDescriptor else { return }
            let now = CACurrentMediaTime()
            let elapsed = Float(now - lastDraw)
            lastDraw = now
            guard let command = renderer.frame(pass: pass, target: target, vertical: vertical,
                                               lightBackground: lightBackground,
                                               reduceMotion: isPaused, elapsed: elapsed) else { return }
            command.present(drawable)
            command.commit()
        }
    }
}
