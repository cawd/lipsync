import SwiftUI

struct SidebarToggle: View {
    let expanded: Bool
    let toggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let weight: CGFloat = contrast == .increased ? 1.5 : 1
        let action = expanded ? "Hide Sidebar" : "Show Sidebar"
        Button(action: toggle) {
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .strokeBorder(lineWidth: weight)
                .frame(width: 15, height: 13)
                .overlay {
                    Capsule()
                        .frame(width: weight, height: expanded ? 12 : 6.5)
                        .offset(x: expanded ? -2.5 : -3.5)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: expanded)
                }
                .frame(width: DesktopStyle.iconSize, height: DesktopStyle.iconSize)
                .contentShape(Rectangle())
                .modifier(DesktopActionAppearance(idleColor: .primary.opacity(0.58)))
        }
        .buttonStyle(.plain)
        .keyboardShortcut("s", modifiers: [.control, .command])
        .accessibilityLabel(action)
        .help("\(action) (⌃⌘S)")
    }
}
