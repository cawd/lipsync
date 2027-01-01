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
        host.view.backgroundColor = ConsentPalette.base
        host.view.accessibilityViewIsModal = true
        let next = ConsentWindow(windowScene: scene)
        next.windowLevel = .normal + 10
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

/// Follows the system appearance. Script can restyle every window, so overrides are ignored.
final class ConsentWindow: UIWindow {
    override var overrideUserInterfaceStyle: UIUserInterfaceStyle {
        get { .unspecified }
        set {}
    }

    /// The rest of the app stays dark whatever the system setting.
    static func darkenOthers() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows where !(window is ConsentWindow) && window.overrideUserInterfaceStyle != .dark {
                window.overrideUserInterfaceStyle = .dark
            }
        }
    }
}

/// Colors shared with the Mac's "Check the code" step.
private struct ConsentPalette {
    static let night = Color(red: 0.07, green: 0.07, blue: 0.16)
    static let base = UIColor { $0.userInterfaceStyle == .dark ? UIColor(night) : .white }
    private static let cyan = Color(red: 0.25, green: 0.78, blue: 1)
    private static let blue = Color(red: 0.33, green: 0.52, blue: 1)
    private static let iris = Color(red: 0.56, green: 0.42, blue: 1)
    private static let violet = Color(red: 0.78, green: 0.5, blue: 0.98)
    private static let coral = Color(red: 1, green: 0.58, blue: 0.5)

    let dark: Bool
    let strong: Bool

    var ink: Color { dark ? .white.opacity(strong ? 1 : 0.94) : .black.opacity(strong ? 1 : 0.86) }
    /// Stronger than the system secondary label, to stay legible on the gradient.
    var quiet: Color { dark ? .white.opacity(strong ? 0.9 : 0.68) : .black.opacity(strong ? 0.85 : 0.62) }
    var fill: Color { dark ? Color(white: strong ? 1 : 0.94) : Color(white: strong ? 0 : 0.12) }
    var onFill: Color { dark ? Self.night : .white }

    var mesh: [Color] {
        let base = dark ? Self.night : .white
        let strength = strong ? 0 : dark ? 0.22 : 0.2
        return [Self.coral, Self.violet, Self.iris,
                Self.iris, Self.blue, Self.cyan,
                Self.blue, Self.iris, Self.blue].map { base.mix(with: $0, by: strength) }
    }
}

private struct ConsentScreen: View {
    let prompt: PairingPrompt
    let replaces: Bool
    let allow: () -> Void
    let decline: () -> Void
    let cancel: () -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 56
    @ScaledMetric(relativeTo: .title) private var iconSize: CGFloat = 34
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// A touch already under way when the screen appears can't approve.
    @State private var armed = false
    @State private var shown = false

    private var palette: ConsentPalette { ConsentPalette(dark: scheme == .dark, strong: contrast == .increased) }

    var body: some View {
        GeometryReader { layout in
            let wide = layout.size.width > layout.size.height
            ScrollView {
                content(wide: wide)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: wide ? 760 : typeSize.isAccessibilitySize ? .infinity : 340)
                    .padding(.horizontal, 24)
                    .padding(.vertical, wide ? 12 : 16)
                    .frame(maxWidth: .infinity, minHeight: layout.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background {
            MeshGradient(width: 3, height: 3, points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, 0.3], [0.5, 0.36], [1, 0.42],
                [0, 1], [0.5, 1], [1, 1]
            ], colors: palette.mesh)
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
        .task {
            shown = true
            try? await Task.sleep(for: .milliseconds(500))
            armed = true
        }
    }

    private func content(wide: Bool) -> some View {
        let stack = wide ? AnyLayout(HStackLayout(spacing: 32)) : AnyLayout(VStackLayout(spacing: 32))
        return stack {
            identity(wide: wide)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(ConsentReveal(shown: shown, reduce: reduceMotion, delay: 0.04, duration: 0.25, rise: 8))
            actions
                .frame(maxWidth: .infinity)
                .modifier(ConsentReveal(shown: shown, reduce: reduceMotion, delay: 0.12, duration: 0.35, rise: 0))
        }
        .font(.subheadline)
        .foregroundStyle(palette.quiet)
    }

    private func identity(wide: Bool) -> some View {
        VStack(spacing: wide ? 8 : 14) {
            VStack(spacing: 10) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: min(iconSize, 56), weight: .light))
                    .accessibilityHidden(true)
                Text(verbatim: prompt.macName)
                    .font(.title3.weight(.medium))
                    .lineLimit(3)
                    .accessibilityAddTraits(.isHeader)
            }
            Text(verbatim: "\(prompt.code.prefix(3)) \(prompt.code.suffix(3))")
                .font(.system(size: min(wide ? codeSize * 0.85 : codeSize, 72), weight: .medium, design: .rounded))
                .monospacedDigit().tracking(1.5)
                .foregroundStyle(palette.ink)
                .lineLimit(1).minimumScaleFactor(0.35)
                .accessibilityLabel("Code \(prompt.code.map(String.init).joined(separator: " "))")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View {
        VStack(spacing: 20) {
            Text(verbatim: BridgeDisclosure.text(replaces: replaces))
                .lineSpacing(2)
                .accessibilityLabel(BridgeDisclosure.spoken(replaces: replaces))
            VStack(spacing: 6) {
                Button { if armed { allow() } } label: {
                    Text("Allow Lip Reading").font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(palette.onFill)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 12)
                        .frame(minWidth: 220, minHeight: 50)
                        // A capsule at one line that still fits wrapped text.
                        .background(palette.fill, in: RoundedRectangle(cornerRadius: 25, style: .circular))
                        .contentShape(RoundedRectangle(cornerRadius: 25, style: .circular))
                }
                let row = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 12))
                row {
                    Button(action: decline) { secondary("Not My Mac") }
                    Button(action: cancel) { secondary("Cancel") }
                }
            }
            .buttonStyle(ConsentPressStyle())
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func secondary(_ title: String) -> some View {
        Text(verbatim: title)
            .fontWeight(.medium)
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

/// Settles before approval is armed.
private struct ConsentReveal: ViewModifier {
    let shown: Bool
    let reduce: Bool
    let delay: Double
    let duration: Double
    let rise: CGFloat

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduce ? 0 : rise)
            .animation(reduce ? .easeInOut(duration: 0.2) : .easeOut(duration: duration).delay(delay), value: shown)
    }
}

private struct ConsentPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
