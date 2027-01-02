import SwiftUI

enum SettingsMetrics {
    static let rowHeight: CGFloat = 42
    static let spacing: CGFloat = 10
    static let groupSpacing: CGFloat = 22
}

/// A titled box of related settings. The box lines up with the reading bar
/// on the other pages, and its text with theirs.
struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(DesktopStyle.phrase.weight(.semibold))
                .padding(.horizontal, DesktopStyle.inset)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { ReadingPlate(shape: DesktopStyle.surface, active: false) }
        }
        .accessibilityElement(children: .contain)
    }
}

struct SettingsDivider: View {
    var body: some View {
        DesktopStyle.separator.padding(.horizontal, DesktopStyle.inset)
    }
}

/// One setting: its label on the left and its controls on the right.
struct SettingsRow<Label: View, Controls: View>: View {
    @ViewBuilder var label: Label
    @ViewBuilder var controls: Controls

    var body: some View {
        HStack(spacing: SettingsMetrics.spacing) {
            VStack(alignment: .leading, spacing: 3) { label }
                .frame(maxWidth: .infinity, alignment: .leading)
            controls
        }
        .modifier(SettingsRowFrame())
    }
}

struct SettingsRowFrame: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(DesktopStyle.phrase)
            .padding(.horizontal, DesktopStyle.inset)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: SettingsMetrics.rowHeight, alignment: .leading)
    }
}

/// A line under a setting's label.
struct SettingsNote: View {
    let text: String
    var warning = false

    var body: some View {
        Group {
            if warning {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                    Text(text)
                }
            } else {
                Text(text)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 2)
    }
}

/// A label that flips the switch across from it.
struct SettingsSwitchLabel: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Text(title)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { isOn.toggle() }
            .accessibilityHidden(true)
    }
}

struct SettingsChevron: View {
    var expanded = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.primary.opacity(contrast == .increased ? 0.7 : 0.34))
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .accessibilityHidden(true)
    }
}

/// A whole row that acts as one button.
struct SettingsRowButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

struct SettingsButton: ButtonStyle {
    enum Kind { case plain, prominent, destructive }
    var kind = Kind.plain
    var padding: CGFloat = 10

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, kind: kind, padding: padding)
    }

    private struct Face: View {
        let configuration: Configuration
        let kind: Kind
        let padding: CGFloat
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            let lift = !enabled ? 0 : configuration.isPressed ? 0.1 : hovered ? 0.05 : 0
            configuration.label
                .font(DesktopStyle.fieldLabel)
                .lineLimit(1)
                .foregroundStyle(ink)
                .padding(.horizontal, padding)
                .frame(minHeight: 24)
                .background {
                    if kind == .prominent && enabled {
                        shape.fill(Color.accentColor).overlay { shape.fill(.black.opacity(lift * 1.5)) }
                    } else {
                        shape.fill(.primary.opacity((contrast == .increased ? 0.16 : 0.08) + lift))
                    }
                }
                .opacity(enabled ? 1 : 0.6)
                .contentShape(shape)
                .onHover { hovered = $0 }
        }

        private var ink: Color {
            guard enabled else { return Color(nsColor: .disabledControlTextColor) }
            switch kind {
            case .plain: return .primary
            case .prominent: return .white
            case .destructive: return DesktopStyle.destructive
            }
        }
    }
}
