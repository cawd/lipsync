import AppKit
import SwiftUI

/// Shared layout, motion and illustration for first-run setup.
enum SetupMotion {
    static let move = Animation.spring(response: 0.55, dampingFraction: 1)
    static let settle = Animation.spring(response: 0.8, dampingFraction: 1)
    static let fade = Animation.easeInOut(duration: 0.2)

    static func text(_ reduce: Bool, delay: Double = 0.18) -> AnyTransition {
        if reduce { return .opacity.animation(fade) }
        return .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.35).delay(delay)),
                           removal: .opacity.animation(.easeIn(duration: 0.15)))
    }

    static func screen(_ reduce: Bool, delay: Double = 0.12, duration: Double = 0.3) -> AnyTransition {
        if reduce { return .opacity.animation(fade) }
        let soft = AnyTransition.modifier(active: SoftFocus(amount: 1), identity: SoftFocus(amount: 0))
        return .asymmetric(insertion: soft.animation(.easeOut(duration: duration).delay(delay)),
                           removal: soft.animation(.easeIn(duration: 0.15)))
    }
}

private struct SoftFocus: ViewModifier {
    let amount: Double
    func body(content: Content) -> some View {
        content.opacity(1 - amount).blur(radius: 8 * amount)
    }
}

/// The workspace comes into focus after a successful pairing.
struct FocusReveal: ViewModifier {
    let amount: Double
    func body(content: Content) -> some View {
        content
            .blur(radius: 16 * amount)
            .scaleEffect(1 + 0.03 * amount)
            .opacity(1 - amount)
    }
}

struct SetupPalette {
    let dark: Bool
    let strong: Bool
    init(_ scheme: ColorScheme, _ contrast: ColorSchemeContrast) {
        dark = scheme == .dark
        strong = contrast == .increased
    }

    /// Matches the workspace and its sidebar.
    var stage: Color { dark ? Color(white: 0.145) : .white }
    var panel: Color { dark ? Color(white: 0.105) : Color(white: 0.96) }
    var hairline: Color { Color.primary.opacity(strong ? 0.4 : dark ? 0.08 : 0.06) }
    var bezel: Color { dark ? Color(white: 0.05) : Color(white: 0.11) }
    var rim: Color { dark ? Color(white: strong ? 0.6 : 0.36) : Color(white: strong ? 0.1 : 0.42) }
    var shadow: Color { .black.opacity(dark ? 0.45 : 0.16) }

    static let cyan = Color(red: 0.25, green: 0.78, blue: 1)
    static let night = Color(red: 0.07, green: 0.07, blue: 0.16)
    static let blue = Color(red: 0.33, green: 0.52, blue: 1)
    static let iris = Color(red: 0.56, green: 0.42, blue: 1)
    static let violet = Color(red: 0.78, green: 0.5, blue: 0.98)
    static let coral = Color(red: 1, green: 0.58, blue: 0.5)
}

@MainActor struct SetupMetrics {
    let size: CGSize
    var compact: Bool { size.height < 450 }
    var panel: CGFloat { compact ? 180 : 200 }
    var stage: CGFloat { min(420, max(160, size.height - panel)) }
    var top: CGFloat { max(0, (size.height - stage - panel) / 2) }
    var scale: CGFloat { min(1, stage / 280) }
    var middle: CGFloat { stage / 2 + 8 }

    /// The largest install code that fits on the raised iPhone.
    var code: CGFloat { min(ClipCode.size, stage - codeTop - codeInset - 14) }
    var codeTop: CGFloat { compact ? 14 : 26 }
    var codeWidth: CGFloat { code + (compact ? 40 : 54) }
    var codeInset: CGFloat { compact ? 30 : 40 }
}

/// Stage above, fixed text and action slots below.
struct SetupLayout<Stage: View, Header: View, Title: View, Detail: View, Footer: View>: View {
    var merged = false
    @ViewBuilder let stage: (SetupMetrics) -> Stage
    @ViewBuilder let header: Header
    @ViewBuilder let title: Title
    @ViewBuilder let detail: Detail
    @ViewBuilder let footer: Footer
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = SetupPalette(scheme, contrast)
        GeometryReader { bounds in
            let m = SetupMetrics(size: bounds.size)
            VStack(spacing: 0) {
                palette.stage.frame(height: m.top)
                stage(m)
                    .frame(width: m.size.width, height: m.stage)
                    .clipped()
                    .background(palette.stage)
                VStack(spacing: 0) {
                    ZStack { title }
                        .frame(height: 28)
                        .padding(.top, m.compact ? 14 : 20)
                    // Each step's text and actions travel as one block, so the
                    // actions always sit the same distance under the text.
                    ZStack(alignment: .top) { detail }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, m.compact ? 4 : 6)
                    footer
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .opacity(palette.strong ? 1 : 0.8)
                        .padding(.bottom, m.compact ? 12 : 16)
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity)
                .frame(height: m.panel + m.top)
                .background(merged ? palette.stage : palette.panel)
                .overlay(alignment: .top) {
                    Rectangle().fill(palette.hairline).frame(height: 1).opacity(merged ? 0 : 1)
                }
            }
        }
        .overlay(alignment: .top) {
            HStack(spacing: 4) {
                Spacer()
                header
            }
            .padding(.horizontal, DesktopStyle.inset)
            .frame(height: ConnectPage.headerHeight)
        }
    }
}

struct SetupTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 22, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Wraps text into lines of similar length, so no word is left alone.
struct BalancedText: Layout {
    private func fit(_ proposal: ProposedViewSize, _ view: LayoutSubview) -> CGSize {
        let natural = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        guard let limit = proposal.width, limit.isFinite else { return natural }
        let single = view.sizeThatFits(.unspecified)
        guard single.width > limit else { return natural }
        var low = limit / 2, high = limit
        while high - low > 2 {
            let mid = (low + high) / 2
            if view.sizeThatFits(ProposedViewSize(width: mid, height: nil)).height > natural.height + 1 { low = mid }
            else { high = mid }
        }
        return CGSize(width: high, height: natural.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first.map { fit(proposal, $0) } ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

struct SetupDetail: View {
    let text: Text
    init(_ text: Text) { self.text = text }
    init(verbatim text: String) { self.text = Text(verbatim: Self.plain(text)) }

    /// A single sentence reads as a caption here, so it drops its period.
    static func plain(_ text: String) -> String {
        guard text.hasSuffix("."), !text.hasSuffix("..") else { return text }
        let body = text.dropLast()
        return body.contains(where: { ".!?…\n".contains($0) }) ? text : String(body)
    }
    var body: some View {
        BalancedText { text.lineLimit(3).minimumScaleFactor(0.85) }
    }
}

/// The text and actions under a step's title.
struct SetupBlock<Detail: View, Actions: View>: View {
    var spacing: CGFloat = 16
    var actionHeight: CGFloat = 36
    @ViewBuilder let detail: Detail
    @ViewBuilder let actions: Actions
    var body: some View {
        VStack(spacing: spacing) {
            detail
                .font(.system(size: 13))
                .lineSpacing(2)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 400)
            actions.frame(height: actionHeight)
        }
    }
}

struct SetupPrimaryButton: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }
    var body: some View {
        Button {
            if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
            action()
        } label: {
            Text(verbatim: title)
                .font(DesktopStyle.fieldLabel)
                .contentTransition(.identity)
                .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                .padding(.horizontal, 20)
                .frame(minWidth: 140, minHeight: 36)
                .background(.primary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(SetupPressStyle())
        .keyboardShortcut(.defaultAction)
    }
}

private struct SetupPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct SetupSecondaryButton: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(DesktopStyle.fieldLabel)
                .padding(.horizontal, 8)
                .frame(height: DesktopStyle.iconSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(DesktopActionAppearance())
    }
}

struct SetupIcon: View {
    let size: CGFloat
    var body: some View {
        // The system icon image carries transparent margins around its tile.
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size * 1.24, height: size * 1.24)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: Screens

enum SetupTone: Equatable { case vivid, calm, deep, muted, black }

/// A soft wallpaper in the colors of the app icon.
struct SetupWallpaper: View {
    var tone = SetupTone.vivid
    var drifts = false
    var wide = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let palette = SetupPalette(scheme, contrast)
        let base = palette.dark || tone == .deep ? SetupPalette.night : Color.white
        let strength: Double = switch tone {
        case .deep: 0.2
        case .vivid: palette.dark ? 0.7 : 0.78
        case .calm: palette.strong ? 0 : palette.dark ? 0.22 : 0.2
        case .muted: palette.dark ? 0.3 : 0.24
        case .black: 0
        }
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !drifts || reduceMotion)) { clock in
            let t = drifts && !reduceMotion ? clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600) : 0
            let a = Float(sin(t * 0.45)) * 0.08, b = Float(cos(t * 0.35)) * 0.07
            let colors: [Color] = wide
                ? [SetupPalette.cyan, SetupPalette.blue, SetupPalette.iris,
                   SetupPalette.blue, SetupPalette.iris, SetupPalette.violet,
                   SetupPalette.iris, SetupPalette.violet, SetupPalette.coral]
                : [SetupPalette.coral, SetupPalette.violet, SetupPalette.iris,
                   SetupPalette.iris, SetupPalette.blue, SetupPalette.cyan,
                   SetupPalette.blue, SetupPalette.iris, SetupPalette.blue]
            MeshGradient(width: 3, height: 3, points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, (wide ? 0.5 : 0.3) + b], [0.5 + a, (wide ? 0.5 : 0.36) + b], [1, (wide ? 0.5 : 0.42) - b],
                [0, 1], [0.5, 1], [1, 1]
            ], colors: colors.map { tone == .black ? .black : base.mix(with: $0, by: strength) })
        }
        .saturation(tone == .muted ? 0 : 1)
        .accessibilityHidden(true)
    }
}

/// The dotted wave from the app icon, drawn to the icon tile's proportions.
struct SetupSwarm: View {
    var moving = false
    /// Columns beyond this fraction stay dim.
    var fill: Double = 1
    var ink: Color? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// x, y, radius, color and opacity on the icon's 1024 grid.
    private static let dots: [(Double, Double, Double, UInt32, Double)] = [
        (172, 512, 26.1, 0x75b3ff, 1), (240, 425, 24.4, 0x4ccbff, 0.98), (240, 490, 27.8, 0x7fe4ff, 1), (240, 554, 24.4, 0x52eaff, 0.98),
        (308, 402, 14.9, 0x22dfff, 0.92), (308, 473, 25.5, 0x6ceaff, 0.98), (308, 545, 29.1, 0xabeeff, 1), (308, 616, 25.5, 0xace6ff, 0.98),
        (308, 687, 14.9, 0x95c0ff, 0.92), (376, 455, 15.4, 0x64e2ff, 0.92), (376, 529, 26.3, 0xafe5ff, 0.98), (376, 602, 30, 0xbfd2ff, 1),
        (376, 676, 26.3, 0x9c9bff, 0.98), (376, 749, 15.4, 0x7a64ff, 0.92), (444, 445, 15.7, 0x97c8ff, 0.92), (444, 519, 26.8, 0x9fa7ff, 0.98),
        (444, 592, 30.6, 0xb3a8ff, 1), (444, 665, 26.8, 0x9679ff, 0.98), (444, 738, 15.7, 0x9460fb, 0.92), (512, 367, 15.8, 0x7c72ff, 0.92),
        (512, 440, 27, 0x967fff, 0.98), (512, 512, 30.7, 0xb398ff, 1), (512, 584, 27, 0xcd9df8, 0.98), (512, 657, 15.8, 0xffb4e6, 0.92),
        (580, 286, 15.7, 0x7a51ff, 0.92), (580, 359, 26.8, 0xb68bfb, 0.98), (580, 432, 30.6, 0xf0c9f7, 1), (580, 505, 26.8, 0xffb7c9, 0.98),
        (580, 579, 15.7, 0xff8466, 0.92), (648, 275, 15.4, 0xda99f2, 0.92), (648, 348, 26.3, 0xffbedb, 0.98), (648, 422, 30, 0xffc0ba, 1),
        (648, 495, 26.3, 0xfd9471, 0.98), (648, 569, 15.4, 0xda739c, 0.92), (716, 337, 14.9, 0xff8871, 0.92), (716, 408, 25.5, 0xfb9376, 0.98),
        (716, 479, 29.1, 0xedafbf, 1), (716, 551, 25.5, 0xd28fd8, 0.98), (716, 622, 14.9, 0xaa70ff, 0.92), (784, 470, 24.4, 0xc18eff, 0.98),
        (784, 534, 27.8, 0xc5aeff, 1), (784, 599, 24.4, 0x9d93ff, 0.98), (852, 512, 26.1, 0x8cb6ff, 1),
    ]

    var body: some View {
        let live = moving && !reduceMotion
        GeometryReader { bounds in
            wave(live, in: bounds.size)
        }
        .accessibilityHidden(true)
    }

    private static let lift = 34.0

    private func wave(_ live: Bool, in frame: CGSize) -> some View {
        // The dots span 140...884 across and 250...774 down.
        let k = min(frame.width / 744, frame.height / 524)
        // A canvas clips, so it reaches past the layout by the wave's travel.
        let margin = ceil(Self.lift * k) + 1
        return TimelineView(.animation(minimumInterval: 1 / 30, paused: !live)) { clock in
            let t = live ? clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600) : 0
            Canvas { context, size in
                for (x, y, radius, hex, alpha) in Self.dots {
                    let u = (x - 172) / 680
                    let lift = live ? sin(u * 5 - t * 3) * Self.lift * sin(.pi * (0.1 + 0.8 * u)) : 0
                    let c = CGPoint(x: size.width / 2 + (x - 512) * k, y: size.height / 2 + (y - 512 + lift) * k)
                    let lit = min(1, max(0, fill * 11 - (u * 10).rounded()))
                    let color = ink ?? Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255,
                                             blue: Double(hex & 255) / 255)
                    context.opacity = (0.16 + 0.84 * lit) * alpha
                    let d = radius * k
                    context.fill(Path(ellipseIn: CGRect(x: c.x - d, y: c.y - d, width: d * 2, height: d * 2)),
                                 with: .color(color))
                }
            }
        }
        .frame(width: frame.width, height: frame.height + 2 * margin)
        .position(x: frame.width / 2, y: frame.height / 2)
    }
}

/// The iPhone app's consent screen, mirrored for the illustrated iPhone.
/// Measurements are in iPhone points and follow `ConsentScreen`.
struct ConsentArt: View {
    let macName: String
    let code: String
    let scale: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    /// Height of the content in iPhone points, without the empty touch
    /// area under the last row.
    static let height: CGFloat = 240

    var body: some View {
        let k = scale
        let secondary = Color(red: 235 / 255, green: 235 / 255, blue: 245 / 255)
            .opacity(contrast == .increased ? 0.8 : 0.6)
        VStack(spacing: 18 * k) {
            VStack(spacing: 12 * k) {
                Text(verbatim: macName)
                    .font(.system(size: 20 * k, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: 280 * k)
                    .frame(height: 25 * k)
                    .accessibilityHidden(true)
                Text(verbatim: "\(code.prefix(code.count / 2)) \(code.suffix(code.count / 2))")
                    .font(.system(size: 40 * k, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .tracking(1.5 * k)
                    .fixedSize()
                    .frame(height: 48 * k)
                    .accessibilityLabel("Pairing code \(code.map(String.init).joined(separator: " "))")
            }
            .foregroundStyle(.white)
            Group {
                Text(verbatim: "Share face motion and images\nwhile reading or previewing.")
                    .font(.system(size: 13 * k))
                    .lineSpacing(2 * k)
                    .multilineTextAlignment(.center)
                    .fixedSize()
                    .frame(height: 36 * k)
                VStack(spacing: 4 * k) {
                    Text(verbatim: "Allow Lip Reading")
                        .font(.system(size: 17 * k, weight: .semibold))
                        .foregroundStyle(.white)
                        .fixedSize()
                        .frame(width: 176 * k, height: 48 * k)
                        .background(Color(white: 0.125), in: Capsule())
                        .overlay(Capsule().strokeBorder(
                            LinearGradient(colors: [.white.opacity(0.2), .white.opacity(0.03), .white.opacity(0.1)],
                                           startPoint: .top, endPoint: .bottom), lineWidth: 1))
                    HStack(spacing: 28 * k) {
                        Text(verbatim: "Not My Mac")
                        Text(verbatim: "Cancel")
                    }
                    .font(.system(size: 15 * k))
                    .fixedSize()
                    .frame(height: 44 * k)
                }
            }
            .foregroundStyle(secondary)
            .accessibilityHidden(true)
        }
        .frame(height: Self.height * k, alignment: .top)
        .allowsHitTesting(false)
    }
}

// MARK: Devices

struct PhonePose: Equatable {
    var width: CGFloat
    /// Horizontal center and top edge within the stage.
    var x: CGFloat
    var top: CGFloat
    /// 0 is an iPhone, 1 is the app icon's tile.
    var tile: CGFloat = 0
    var height: CGFloat {
        // Fold the height early so the lower edge clears the stage.
        let rest = 1 - min(1, max(0, tile))
        return width * (2.1 - 1.1 * (1 - rest * rest * rest * rest))
    }

    static func centered(width: CGFloat, x: CGFloat, y: CGFloat, tile: CGFloat = 0) -> PhonePose {
        var pose = PhonePose(width: width, x: x, top: 0, tile: tile)
        pose.top = y - pose.height / 2
        return pose
    }
}

/// One iPhone that travels between poses. Its geometry is interpolated per
/// frame so corners, bezel and screen content stay in proportion.
struct PhoneArt<Content: View>: View, Animatable {
    nonisolated var pose: PhonePose
    nonisolated var stage: CGFloat
    var tone: SetupTone
    var drifts = false
    /// Shows the app icon over the folded tile.
    var showsIcon = false
    /// Receives the current width and the height of the visible screen.
    @ViewBuilder let content: (CGFloat, CGFloat) -> Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(AnimatablePair(pose.width, pose.tile), AnimatablePair(pose.x, pose.top)) }
        set { pose = PhonePose(width: newValue.first.first, x: newValue.second.first,
                               top: newValue.second.second, tile: newValue.first.second) }
    }

    var body: some View {
        let palette = SetupPalette(scheme, contrast)
        let w = max(8, pose.width), h = pose.height, tile = min(1, max(0, pose.tile))
        let radius = w * (0.17 + 0.06 * tile)
        let bezel = max(2.5, min(6, w * 0.028)) * (1 - tile)
        let outer = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let inner = RoundedRectangle(cornerRadius: max(1, radius - bezel), style: .continuous)
        let visible = max(0, min(h, stage - pose.top) - bezel)
        ZStack(alignment: .top) {
            outer.fill(palette.bezel)
                .shadow(color: palette.shadow, radius: min(18, w * 0.08), y: min(8, w * 0.035))
            outer.strokeBorder(palette.rim, lineWidth: 1.2)
            ZStack(alignment: .top) {
                SetupWallpaper(tone: tone, drifts: drifts)
                    // Darken ahead of the white digits on the consent screen.
                    .transaction(value: tone) { if tone == .black { $0.animation = .easeOut(duration: 0.15) } }
                LinearGradient(colors: [Color(red: 0.2, green: 0.2, blue: 0.28), SetupPalette.night],
                               startPoint: .top, endPoint: .bottom).opacity(min(1, tile * 1.6))
                content(w, visible)
                    .frame(width: w - 2 * bezel, height: visible, alignment: .top)
                Capsule().fill(palette.bezel)
                    .frame(width: min(64, w * 0.27), height: min(18, w * 0.075))
                    .padding(.top, min(8, w * 0.03))
                    .opacity(1 - tile)
            }
            .frame(width: w - 2 * bezel, height: h - 2 * bezel)
            .clipShape(inner)
            .padding(bezel)
            if showsIcon {
                SetupIcon(size: w)
                    .frame(width: w, height: h)
                    .transition(.opacity.animation(.easeInOut(duration: 0.35).delay(0.3)))
            }
        }
        .frame(width: w, height: h)
        .position(x: pose.x, y: pose.top + h / 2)
    }
}

/// A laptop in the same style. `width` spans the lid.
struct MacArt<Content: View>: View {
    let width: CGFloat
    var tone = SetupTone.vivid
    var drifts = false
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast


    var body: some View {
        let palette = SetupPalette(scheme, contrast)
        let lid = width * 0.64
        let bezel = max(3, width * 0.022)
        let outer = UnevenRoundedRectangle(topLeadingRadius: width * 0.05, bottomLeadingRadius: 2,
                                           bottomTrailingRadius: 2, topTrailingRadius: width * 0.05,
                                           style: .continuous)
        let inner = UnevenRoundedRectangle(topLeadingRadius: width * 0.05 - bezel, bottomLeadingRadius: 1,
                                           bottomTrailingRadius: 1, topTrailingRadius: width * 0.05 - bezel,
                                           style: .continuous)
        VStack(spacing: 0) {
            ZStack {
                outer.fill(palette.bezel)
                outer.stroke(palette.rim, lineWidth: 1)
                ZStack(alignment: .top) {
                    SetupWallpaper(tone: tone, drifts: drifts, wide: true)
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                    UnevenRoundedRectangle(bottomLeadingRadius: width * 0.01, bottomTrailingRadius: width * 0.01)
                        .fill(palette.bezel)
                        .frame(width: width * 0.11, height: width * 0.022)
                }
                .clipShape(inner)
                .padding(bezel)
            }
            .frame(width: width, height: lid)
            ZStack(alignment: .top) {
                UnevenRoundedRectangle(topLeadingRadius: 1, bottomLeadingRadius: width * 0.04,
                                       bottomTrailingRadius: width * 0.04, topTrailingRadius: 1, style: .continuous)
                    .fill(LinearGradient(colors: palette.dark ? [Color(white: 0.42), Color(white: 0.24)]
                                                              : [Color(white: 0.86), Color(white: 0.68)],
                                         startPoint: .top, endPoint: .bottom))
                UnevenRoundedRectangle(bottomLeadingRadius: 3, bottomTrailingRadius: 3)
                    .fill(.black.opacity(0.14))
                    .frame(width: width * 0.16, height: width * 0.014)
            }
            .frame(width: width * 1.16, height: width * 0.04)
        }
        .compositingGroup()
        .shadow(color: palette.shadow, radius: width * 0.05, y: width * 0.025)
        .frame(width: width * 1.16, height: width * 0.68)
        .accessibilityHidden(true)
    }
}

struct SetupBadge: View {
    let symbol: String
    var tint: Color? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = SetupPalette(scheme, contrast)
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(tint == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .frame(width: 32, height: 32)
            .background(tint ?? (palette.dark ? Color(white: 0.26) : .white), in: Circle())
            .overlay(Circle().strokeBorder(palette.stage, lineWidth: 3).padding(-3))
            .compositingGroup()
            .shadow(color: .black.opacity(palette.dark ? 0.4 : 0.18), radius: 5, y: 2)
            .accessibilityHidden(true)
    }
}
