import SwiftUI

enum WorkspaceSection: String {
    case history = "History"
    case shortcuts = "Shortcuts"
    case learning = "Learning"
    case settings = "Settings"
}

struct WorkspaceSidebar: View {
    let selected: WorkspaceSection
    let select: (WorkspaceSection) -> Void

    var body: some View {
        VStack(spacing: DesktopStyle.rowSpacing) {
            destination(.history, symbol: "clock")
                .keyboardShortcut("1", modifiers: .command)
            destination(.shortcuts, symbol: "command")
                .keyboardShortcut("2", modifiers: .command)
            destination(.learning, symbol: "graduationcap")
                .keyboardShortcut("3", modifiers: .command)
            Spacer(minLength: DesktopStyle.inset)
            Button { select(.settings) } label: {
                Label { Text("Settings") } icon: { SettingsIcon() }
            }
            .buttonStyle(SidebarRowStyle(selected: selected == .settings))
            .accessibilityAddTraits(selected == .settings ? .isSelected : [])
            .keyboardShortcut(",", modifiers: .command)
        }
        .labelStyle(SidebarLabelStyle())
        .padding(.top, ConnectPage.headerHeight)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
    }

    private func destination(_ section: WorkspaceSection, symbol: String) -> some View {
        Button { select(section) } label: {
            Label(section.rawValue, systemImage: symbol)
        }
        .buttonStyle(SidebarRowStyle(selected: selected == section))
        .accessibilityAddTraits(selected == section ? .isSelected : [])
    }
}

private struct SidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 9) {
            configuration.icon
                .symbolRenderingMode(.monochrome)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            configuration.title.lineLimit(1)
        }
        .font(.system(size: 14))
    }
}

private struct SidebarRowStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(SidebarRow(selected: selected, pressed: configuration.isPressed))
    }
}

private struct SidebarRow: ViewModifier {
    let selected: Bool
    let pressed: Bool
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private var tint: Double {
        let selection = contrast == .increased ? 0.18 : 0.085
        if pressed { return selection + 0.04 }
        if selected { return selection }
        return hovered ? 0.045 : 0
    }

    func body(content: Content) -> some View {
        let active = hovered || pressed || selected || contrast == .increased
        content
            .fontWeight(selected ? .medium : .regular)
            .foregroundStyle(.primary.opacity(active ? 1 : 0.82))
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .padding(.horizontal, 10)
            .background(.primary.opacity(tint), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: tint)
    }
}
