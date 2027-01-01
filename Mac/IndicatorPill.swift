import AppKit
import MetalKit
import Observation
import SwiftUI

/// What the pill and the menu bar item need from the viewer.
@MainActor
protocol IndicatorSource: AnyObject {
    var reading: ReadingSession { get }
    var link: USBState { get }
    var frame: FaceFrame { get }
    var compactMotion: LipMotion.Response? { get }
    var phonePaused: Bool { get }
    var findsNearby: Bool { get }
    var nearby: Bool { get }
}

extension IndicatorSource {
    var status: String {
        if phonePaused { return "Connect your iPhone" }
        switch reading.phase {
        case .recording: return reading.generation == nil ? "Face your iPhone" : "Reading"
        case .finishing, .decoding: return "Transcribing"
        default: break
        }
        if let issue = reading.insertionIssue { return issue }
        if reading.review != nil { return "Check the last phrase" }
        switch link {
        case .disconnected: return "Connect your iPhone"
        case .waitingForApp: return "Open LipSync on your iPhone"
        case .waitingForConnect: return findsNearby && nearby ? "Open LipSync on your iPhone" : "Tap Connect to Mac on your iPhone"
        case .error(let message): return message
        case .connected: break
        }
        switch reading.phase {
        case .off: return "Ready to pair"
        case .preparing, .connecting: return "Connecting"
        case .pairing: return "Check the pairing code"
        case .ready: return reading.canStart ? "Ready" : "Face your iPhone"
        case .recording: return reading.generation == nil ? "Face your iPhone" : "Reading"
        case .finishing, .decoding: return "Transcribing"
        }
    }
}

@MainActor @Observable
final class IndicatorState {
    var frame = IndicatorFrame()
    var canvas = CGRect.zero
    var mode = IndicatorMode.hidden
    var vertical = true
    /// Kept while the text fades out.
    var notice: IndicatorNotice?
    var noticeSize = CGSize.zero
    var warning = false
    var hovering = false
    var showsSwarm = false
    var listening = false
}

enum IndicatorNoticeLayout {
    static let maxWidth: CGFloat = 280
    static let paddingX: CGFloat = 12
    static let paddingY: CGFloat = 9
    static let icon: CGFloat = 16
    static let gap: CGFloat = 8
    static var font: NSFont { .systemFont(ofSize: 13, weight: .medium) }

    /// Box size, including the inset around the surface.
    static func size(for text: String) -> CGSize {
        let chrome = 2 * paddingX + icon + gap
        let limit = maxWidth - chrome
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: limit, height: 200), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font])
        let inset = 2 * IndicatorMotion.inset
        let width = min(limit, ceil(bounds.width) + 2) + chrome
        let height = max(32, min(72, ceil(bounds.height)) + 2 * paddingY)
        return CGSize(width: width + inset, height: height + inset)
    }
}

struct IndicatorPill: View {
    let source: any IndicatorSource
    let state: IndicatorState
    let activate: () -> Void
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var warning: Color { scheme == .dark ? .orange : .orange.mix(with: .black, by: 0.24) }

    var body: some View {
        let frame = state.frame
        let rect = frame.rect
        let canvas = state.canvas
        let session = source.reading
        let outline = RoundedRectangle(cornerRadius: frame.radius, style: .circular)
        let base: Color = scheme == .light ? .white : Color(white: 0.12 * (1 - frame.live))
        Button(action: activate) {
            ZStack {
                outline.fill(base)
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                ZStack {
                    if state.showsSwarm {
                        swarm.opacity(frame.swarm)
                    }
                    if frame.bar > 0 {
                        Capsule(style: .circular)
                            .fill(state.warning ? warning : Color.accentColor)
                            .frame(width: state.vertical ? 3 : 18, height: state.vertical ? 18 : 3)
                            .opacity(frame.bar)
                    }
                    if frame.text > 0, let notice = state.notice {
                        label(notice)
                            .frame(width: max(0, state.noticeSize.width - 2 * IndicatorMotion.inset),
                                   height: max(0, state.noticeSize.height - 2 * IndicatorMotion.inset))
                            .opacity(frame.text)
                    }
                }
                .frame(width: max(0, rect.width), height: max(0, rect.height))
                .clipShape(outline)
                .allowsHitTesting(false)
                outline.strokeBorder(.primary.opacity(contrast == .increased ? 0.66 : state.hovering ? 0.45 : 0.24))
            }
            .frame(width: max(0, rect.width), height: max(0, rect.height))
            .contentShape(outline)
        }
        .buttonStyle(IndicatorButtonStyle())
        .contextMenu {
            if session.canDiscard {
                Button("Discard Reading", role: .destructive) { session.discardReading() }
                Divider()
            }
            Button("Open LipSync", action: open)
            Divider()
            Button("Quit LipSync") { NSApp.terminate(nil) }
        }
        .accessibilityLabel(actionTitle)
        .accessibilityValue(status)
        .accessibilityAction(named: "Open LipSync", open)
        .accessibilityActions {
            if session.canDiscard { Button("Discard Reading") { session.discardReading() } }
        }
        .help("\(actionTitle) · \(status)\nRight-click for LipSync or drag to an edge.")
        .opacity(frame.opacity)
        .offset(x: rect.minX - canvas.minX, y: canvas.maxY - rect.maxY)
        .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
    }

    @ViewBuilder private var swarm: some View {
        if let renderer = PillSwarmRenderer.shared {
            // A fixed field is revealed by the capsule, so it never stretches.
            LiveSwarm(source: source, renderer: renderer, vertical: state.vertical, reading: state.listening,
                      lost: Float(state.frame.lost))
                .frame(width: state.vertical ? 28 : 94, height: state.vertical ? 94 : 28)
        } else {
            Capsule(style: .circular).fill(Color.primary.mix(with: .red, by: state.frame.lost))
                .frame(width: state.vertical ? 2 : 18, height: state.vertical ? 18 : 2)
        }
    }

    private func label(_ notice: IndicatorNotice) -> some View {
        HStack(spacing: IndicatorNoticeLayout.gap) {
            Image(systemName: notice.kind == .problem ? "exclamationmark.circle.fill" : "info.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(notice.kind == .problem ? warning : Color.secondary)
                .frame(width: IndicatorNoticeLayout.icon)
            Text(notice.text)
                .font(Font(IndicatorNoticeLayout.font))
                .foregroundStyle(.primary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, IndicatorNoticeLayout.paddingX)
    }

    private var actionTitle: String {
        let session = source.reading
        switch state.mode {
        case .reading: return session.phase == .recording && session.indicatorStarted ? "Stop Reading" : "LipSync"
        case .learning where session.canStart: return "Start Reading"
        default: return "Open LipSync"
        }
    }

    private var status: String {
        switch state.mode {
        case .notice(let notice): notice.text
        case .seeking: source.reading.generation == nil ? "Face your iPhone" : "Ready"
        case .learning where !state.warning: "Check the last phrase"
        default: source.status
        }
    }
}

private struct IndicatorButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// Only the active pill observes the incoming mesh. Drop the Metal view at rest.
private struct LiveSwarm: View {
    let source: any IndicatorSource
    let renderer: PillSwarmRenderer
    let vertical: Bool
    let reading: Bool
    let lost: Float
    @State private var motion = LipMotion()

    var body: some View {
        SwarmCanvas(renderer: renderer, vertical: vertical, response: reading ? (source.compactMotion ?? motion.response) : .init(),
                    reading: reading, lost: lost)
            .onChange(of: reading ? source.frame.timestamp : nil, initial: true) {
                if reading { motion.update(source.frame) }
            }
    }
}

private struct SwarmCanvas: NSViewRepresentable {
    let renderer: PillSwarmRenderer
    let vertical: Bool
    let response: LipMotion.Response
    let reading: Bool
    let lost: Float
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
        view.lost = lost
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
        var lost: Float = 0
        private var lastDraw = CACurrentMediaTime()

        override func draw(_ rect: NSRect) {
            guard let renderer, let drawable = currentDrawable, let pass = currentRenderPassDescriptor else { return }
            let now = CACurrentMediaTime()
            let elapsed = Float(now - lastDraw)
            lastDraw = now
            guard let command = renderer.frame(pass: pass, target: target, vertical: vertical,
                                               lightBackground: lightBackground,
                                               reduceMotion: isPaused, elapsed: elapsed, lost: lost) else { return }
            command.present(drawable)
            command.commit()
        }
    }
}
