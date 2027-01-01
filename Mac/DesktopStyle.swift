import SwiftUI

/// The reading bar is one inset from the window edge. Text sits one inset
/// farther in, whether it's a live draft, a saved phrase or a shortcut.
enum DesktopStyle {
    static let inset: CGFloat = 14
    static let rowPadding: CGFloat = 12
    static let rowSpacing: CGFloat = 2
    static let plateRadius: CGFloat = surfaceRadius
    static let plateHeight: CGFloat = 52
    static let draftTextHeight: CGFloat = 60
    static let maxDraftHeight = draftTextHeight + 2 * rowPadding
    static let plateSpacing: CGFloat = 12
    static let borderWidth: CGFloat = 0.75
    static let surfaceRadius: CGFloat = 12
    static let iconSize: CGFloat = 28
    static let actionSpacing: CGFloat = 8
    static let actionWidth = 2 * iconSize + actionSpacing
    static let actionMargin: CGFloat = 16

    static let phrase: Font = .body
    static let fieldLabel: Font = phrase.weight(.medium)
    static let surface = RoundedRectangle(cornerRadius: surfaceRadius, style: .continuous)
    static let hover = Color.primary.opacity(0.045)
    static let destructive = Color.red.mix(with: .primary, by: 0.2)

    static var separator: some View {
        Rectangle()
            .fill(.primary.opacity(0.08))
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

struct DesktopKeycap: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .font(DesktopStyle.fieldLabel)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .frame(minHeight: 24)
            .background(.primary.opacity(contrast == .increased ? 0.16 : 0.065),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// Apply to the full tap target so the padding responds to hover too.
struct DesktopActionAppearance: ViewModifier {
    var highlighted = false
    var highlightColor: Color? = nil
    var idleColor: Color = Color(nsColor: .secondaryLabelColor)
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        let active = highlighted || hovered || focused
        let ink = highlightColor ?? (scheme == .dark ? Color.white : .black)
        let idle = enabled ? idleColor : Color(nsColor: .disabledControlTextColor)
        content
            .foregroundStyle(active && enabled ? ink : idle)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
            .onHover { hovered = $0 }
    }
}

struct DesktopActionIcon: LabelStyle {
    var highlightColor: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .font(.body)
            .symbolRenderingMode(.monochrome)
            .frame(width: DesktopStyle.iconSize, height: DesktopStyle.iconSize)
            .contentShape(Rectangle())
            .modifier(DesktopActionAppearance(highlightColor: highlightColor))
    }
}

/// A six-tooth outline drawn at toolbar size.
struct SettingsIcon: View {
    var body: some View {
        Path { path in
            for tooth in 0..<6 {
                let angle = Double(tooth) * .pi / 3
                func point(_ offset: Double, _ radius: Double) -> CGPoint {
                    CGPoint(x: 8 + sin(angle + offset) * radius, y: 8 - cos(angle + offset) * radius)
                }
                if tooth == 0 { path.move(to: point(-0.34, 5.3)) }
                path.addLine(to: point(-0.18, 7.2))
                path.addLine(to: point(0.18, 7.2))
                path.addLine(to: point(0.34, 5.3))
                path.addLine(to: point(.pi / 3 - 0.34, 5.3))
            }
            path.closeSubpath()
            path.addEllipse(in: CGRect(x: 5.65, y: 5.65, width: 4.7, height: 4.7))
        }
        .stroke(style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))
        .frame(width: 16, height: 16)
    }
}

struct DesktopEmptyState: View {
    let icon: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title)
                .foregroundStyle(.secondary)
                .frame(height: DesktopStyle.iconSize)
                .accessibilityHidden(true)
            Text(title).font(.title3.weight(.semibold))
            Text(detail).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
    }
}

struct PreferenceSwitch: ToggleStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let off = Color(white: scheme == .dark ? 0.32 : 0.91)
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(configuration.isOn ? Color.blue : off)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: 16, height: 16).padding(2)
                }
                .overlay {
                    if contrast == .increased {
                        Capsule().strokeBorder(.primary.opacity(0.65), lineWidth: 1)
                    }
                }
                .frame(width: 32, height: 20)
                .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: configuration.isOn)
                .frame(height: DesktopStyle.iconSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(configuration).toggleStyle(.switch) }
    }
}
