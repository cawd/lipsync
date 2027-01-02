import AppKit
import SwiftUI

/// The status box while no iPhone is connected, in the style of setup.
struct IdleConnectionCard: View {
    let state: IdleConnection
    let viewer: Viewer
    @Binding var confirmingForget: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var narrow = false

    private static let height: CGFloat = 84
    private var palette: SetupPalette { SetupPalette(scheme, contrast) }
    private var appName: String { PairingChannel.current.appName }

    var body: some View {
        HStack(spacing: 0) {
            art
            let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                text.frame(maxWidth: .infinity, alignment: .leading)
                action.fixedSize()
            }
            .padding(.horizontal, narrow ? 12 : 16)
            .padding(.vertical, DesktopStyle.rowPadding)
        }
        .frame(maxWidth: .infinity, minHeight: Self.height)
        .fixedSize(horizontal: false, vertical: true)
        .background(palette.panel)
        .clipShape(DesktopStyle.surface)
        .overlay {
            DesktopStyle.surface.strokeBorder(Color.primary.opacity(palette.strong ? 0.45 : 0.09),
                                              lineWidth: DesktopStyle.borderWidth)
        }
        .contentShape(DesktopStyle.surface)
        .onGeometryChange(for: Bool.self) { $0.size.width < 440 } action: { narrow = $0 }
        .animation(reduceMotion ? nil : SetupMotion.fade, value: state)
        // Fill the whole box, over the panel's own padding.
        .padding(.horizontal, -DesktopStyle.inset)
        .padding(.vertical, -DesktopStyle.rowPadding)
        .contextMenu {
            if viewer.reading.remembersPhone {
                if state == .paused { Button("Pair Another iPhone", action: viewer.presentSetup) }
                Button("Forget iPhone") { confirmingForget = true }
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Art

    private var failure: String? {
        if case .failed(let message) = state { message } else { nil }
    }

    private var art: some View {
        let width: CGFloat = narrow ? 72 : 104
        let phone: CGFloat = narrow ? 48 : 60
        let top: CGFloat = 14
        return GeometryReader { bounds in
            let stage = bounds.size.height
            ZStack {
                PhoneArt(pose: PhonePose(width: phone, x: width / 2, top: top), stage: stage,
                         tone: failure == nil ? .vivid : .muted) { w, visible in
                    Group {
                        if failure == nil {
                            SetupIcon(size: w * 0.5)
                        } else {
                            SetupSwarm(ink: .primary.opacity(0.14)).frame(width: w * 0.68, height: w * 0.48)
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .padding(.top, 6)
                }
                if let failure {
                    SetupBadge(symbol: NearbySetupView.failure(failure).symbol)
                        .scaleEffect(0.7)
                        .position(x: width / 2 + phone / 2 - 2, y: stage - 20)
                }
            }
            .frame(width: width, height: stage)
        }
        .frame(width: width)
        .background(palette.stage)
        .clipped()
        .overlay(alignment: .trailing) { Rectangle().fill(palette.hairline).frame(width: 1) }
        .accessibilityHidden(true)
    }

    // MARK: Text

    private var title: String {
        switch state {
        case .unpaired: "Connect your iPhone"
        case .waiting, .paused: "iPhone disconnected"
        case .reconnecting: "Reconnecting"
        case .failed(let message): NearbySetupView.failure(message).title
        }
    }

    private var detail: Text? {
        switch state {
        case .unpaired, .waiting: Text("Open \(Text(verbatim: appName).fontWeight(.semibold)) on your iPhone")
        case .failed(let message): Text(verbatim: SetupDetail.plain(message))
        case .paused, .reconnecting: nil
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(2)
            if let detail {
                detail
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    // MARK: Action

    @ViewBuilder private var action: some View {
        switch state {
        case .unpaired:
            CardButton("Connect", action: viewer.presentSetup)
                .accessibilityLabel("Connect your iPhone")
        case .waiting:
            // The saved iPhone may be gone or may have forgotten this Mac.
            CardButton("Pair Again", quiet: true, action: viewer.presentSetup)
                .help("Pair this iPhone again or pair another one")
        case .paused:
            CardButton("Reconnect", action: viewer.reconnectPhone)
        case .reconnecting:
            ProgressView().controlSize(.small).frame(height: 30).accessibilityHidden(true)
        case .failed(NearbyReceiver.localNetworkDenied):
            CardButton("Open Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
            }
        case .failed:
            CardButton("Try Again", action: viewer.presentSetup)
        }
    }
}

/// A smaller `SetupPrimaryButton` that leaves Return to the workspace.
private struct CardButton: View {
    let title: String
    let quiet: Bool
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.colorSchemeContrast) private var contrast

    init(_ title: String, quiet: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.quiet = quiet
        self.action = action
    }

    var body: some View {
        let fill = (contrast == .increased ? 0.16 : 0.07) + (hovered ? 0.05 : 0)
        Button {
            if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
            action()
        } label: {
            Text(verbatim: title)
                .font(DesktopStyle.fieldLabel)
                .foregroundStyle(quiet ? Color.primary : Color(nsColor: .windowBackgroundColor))
                .padding(.horizontal, 16)
                .frame(height: 30)
                .background(Color.primary.opacity(quiet ? fill : hovered ? 0.85 : 1), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(SetupPressStyle())
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}
