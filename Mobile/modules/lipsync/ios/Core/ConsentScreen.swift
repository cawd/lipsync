import SwiftUI
import UIKit

/// Pairing consent lives in its own window above everything script can draw.
@MainActor
final class ConsentCoordinator {
    private var window: UIWindow?
    private var shown: UUID?

    func update() {
        let camera = LipSyncCore.camera
        let prompt = camera.state == .idle && !camera.approvedPrompt ? camera.prompt : nil
        guard prompt?.request != shown else { return }
        hide()
        guard let prompt, let scene = CoreController.keyWindow()?.windowScene else { return }
        let id = prompt.request
        let screen = ConsentScreen(
            prompt: prompt, replaces: camera.remembersMac,
            allow: { _ = CoreController.shared.approve(id) },
            decline: { _ = CoreController.shared.decline(id.uuidString) },
            cancel: { _ = CoreController.shared.disconnect() })
        let host = UIHostingController(rootView: screen)
        host.view.backgroundColor = .black
        host.view.accessibilityViewIsModal = true
        let next = UIWindow(windowScene: scene)
        next.windowLevel = .normal + 10
        next.overrideUserInterfaceStyle = .dark
        next.rootViewController = host
        next.makeKeyAndVisible()
        window = next
        shown = id
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    private func hide() {
        guard let old = window else { return }
        window = nil
        shown = nil
        old.isHidden = true
        old.rootViewController = nil
        CoreController.keyWindow()?.makeKey()
    }
}

private struct ConsentScreen: View {
    let prompt: PairingPrompt
    let replaces: Bool
    let allow: () -> Void
    let decline: () -> Void
    let cancel: () -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 40
    @Environment(\.dynamicTypeSize) private var typeSize
    /// A touch already under way when the screen appears can't approve.
    @State private var armed = false

    var body: some View {
        GeometryReader { layout in
            ScrollView {
                content
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 320)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity, minHeight: layout.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .task {
            try? await Task.sleep(for: .milliseconds(500))
            armed = true
        }
    }

    private var content: some View {
        VStack(spacing: 18) {
            VStack(spacing: 12) {
                Text(verbatim: "Connect to \(prompt.macName)?")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: "\(prompt.code.prefix(3)) \(prompt.code.suffix(3))")
                    .font(.system(size: min(codeSize, 64), weight: .medium, design: .rounded))
                    .monospacedDigit().tracking(1.5)
                    .foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.35)
                    .accessibilityLabel("Code \(prompt.code.map(String.init).joined(separator: " "))")
            }
            Text("Check that this code matches the one on your Mac.")
                .foregroundStyle(.white.opacity(0.85))
            Text("While connected, that Mac can receive your face’s shape and movements. It receives images of your face and lips only while you read."
                 + (replaces ? " This replaces the Mac you paired before." : ""))
                .font(.footnote)
            VStack(spacing: 4) {
                Button { if armed { allow() } } label: {
                    Text("Allow Lip Reading").font(.body.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 142, minHeight: 34)
                        .padding(.horizontal, 5)
                        .foregroundStyle(.white)
                }
                .buttonBorderShape(.capsule)
                .modifier(ConsentButtonStyle())
                HStack(spacing: 28) {
                    Button(action: decline) { Text("Not My Mac").frame(minHeight: 44) }
                    Button(action: cancel) { Text("Cancel").frame(minHeight: 44) }
                }
                .buttonStyle(.plain)
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ConsentButtonStyle: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.buttonStyle(.glass)
        } else {
            content.buttonStyle(.bordered).tint(.white)
        }
    }
}
