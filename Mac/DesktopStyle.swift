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
    static let sheetWidth: CGFloat = 448
    static let sheetInset: CGFloat = 24

    static let phrase: Font = .title3
    static let sheetTitle: Font = .title2.weight(.semibold)
    static let fieldLabel: Font = .body.weight(.medium)
    static let surface = RoundedRectangle(cornerRadius: surfaceRadius, style: .continuous)
    static let hover = Color.primary.opacity(0.045)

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

/// Apply to the full tap target so hovering in the padding also highlights the icon.
struct DesktopActionAppearance: ViewModifier {
    var highlighted = false
    var highlightColor: Color? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        let active = highlighted || hovered || focused
        let ink = highlightColor ?? (scheme == .dark ? Color.white : .black)
        let idle = Color(nsColor: enabled ? .secondaryLabelColor : .disabledControlTextColor)
        content
            .foregroundStyle(active && enabled ? ink : idle)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: active)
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

/// An unfilled 14-point pencil, with a separate line for the cap.
struct EditPencil: View {
    var highlighted = false

    var body: some View {
        Path { stroke in
            stroke.move(to: CGPoint(x: 1, y: 13))
            stroke.addLine(to: CGPoint(x: 1.8, y: 9.6))
            stroke.addLine(to: CGPoint(x: 9.8, y: 1.6))
            stroke.addCurve(to: CGPoint(x: 12.4, y: 4.2),
                            control1: CGPoint(x: 11.5, y: -0.1),
                            control2: CGPoint(x: 14.1, y: 2.5))
            stroke.addLine(to: CGPoint(x: 4.4, y: 12.2))
            stroke.closeSubpath()
            stroke.move(to: CGPoint(x: 8.4, y: 3))
            stroke.addLine(to: CGPoint(x: 11, y: 5.6))
        }
        .stroke(style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
        .frame(width: 14, height: 14)
        .frame(width: DesktopStyle.iconSize, height: DesktopStyle.iconSize)
        .contentShape(Rectangle())
        .modifier(DesktopActionAppearance(highlighted: highlighted))
        .accessibilityHidden(true)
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
