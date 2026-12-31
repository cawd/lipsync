import SwiftUI

/// The Self improvement switch and every correction LipSync has learned.
@MainActor
struct LearningView: View {
    let preferences: LipPreferences
    let session: ReadingSession

    private var library: CorrectionLibrary { session.corrections }

    var body: some View {
        VStack(alignment: .leading, spacing: DesktopStyle.plateSpacing) {
            setting
            DesktopStyle.separator
            if let error = library.error {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button("Try Again") { library.refresh() }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .modifier(DesktopActionAppearance())
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: session.feedbackCount) { library.refresh() }
    }

    private var setting: some View {
        @Bindable var preferences = preferences
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: DesktopStyle.actionSpacing) {
                Text("Self improvement")
                    .font(DesktopStyle.fieldLabel)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { preferences.selfImprovement.toggle() }
                    .accessibilityHidden(true)
                Toggle("Self improvement", isOn: $preferences.selfImprovement)
                    .labelsHidden()
                    .toggleStyle(PreferenceSwitch())
            }
            Text(hint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hint: String {
        if !preferences.selfImprovement && !library.entries.isEmpty {
            return "Off. LipSync keeps these corrections but won’t use them until you turn this on."
        }
        return "When LipSync is unsure, check the phrase beside the pill. Your corrections help with similar words next time."
    }

    @ViewBuilder private var content: some View {
        if !library.entries.isEmpty {
            CorrectionListView(
                entries: library.entries.map {
                    LearnedCorrection(id: $0.id, heard: $0.heard, corrected: $0.corrected, count: $0.count)
                },
                onRemove: { library.remove($0) },
                onClear: { library.clear() })
        } else if library.loaded {
            DesktopEmptyState(icon: "graduationcap", title: "No corrections yet",
                              detail: preferences.selfImprovement
                                  ? "Fix a phrase when LipSync asks, and what it learns appears here. Corrections stay on this Mac."
                                  : "Turn on Self improvement to teach LipSync from your corrections. They stay on this Mac.")
                .frame(maxWidth: 340)
        } else if library.error == nil {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Loading corrections")
        } else {
            Color.clear
        }
    }
}

/// Word spans LipSync has learned from corrections, newest first.
private struct CorrectionListView: View {
    let entries: [LearnedCorrection]
    let onRemove: (String) -> Void
    let onClear: () -> Void
    @State private var confirmingClear = false
    @State private var moreAbove = false
    @State private var moreBelow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                LazyVStack(alignment: .leading, spacing: DesktopStyle.rowSpacing) {
                    ForEach(entries) { entry in
                        CorrectionRow(entry: entry) { onRemove(entry.id) }
                    }
                }
                .padding(.horizontal, DesktopStyle.inset)
                .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: entries)
            }
            .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.minY > 1 }
                action: { _, value in moreAbove = value }
            .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height - $0.visibleRect.maxY > 1 }
                action: { _, value in moreBelow = value }
            .mask {
                VStack(spacing: 0) {
                    if moreAbove {
                        LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                            .frame(height: 10)
                    }
                    Rectangle()
                    if moreBelow {
                        LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: DesktopStyle.inset)
                    }
                }
            }
            .padding(.horizontal, -DesktopStyle.inset)
        }
        .alert("Clear all corrections?", isPresented: $confirmingClear) {
            Button("Clear All", role: .destructive, action: onClear)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("LipSync will forget every correction it learned on this Mac.")
        }
    }

    private var header: some View {
        HStack {
            Text(LearnedCorrection.summary(entries.count))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button("Clear All", role: .destructive) { confirmingClear = true }
                .buttonStyle(.plain)
                .font(.callout)
                .fixedSize()
                .modifier(DesktopActionAppearance(highlightColor: DesktopStyle.destructive,
                                                  idleColor: DesktopStyle.destructive.opacity(0.82)))
                .accessibilityLabel("Clear all corrections")
        }
        .frame(minHeight: DesktopStyle.iconSize)
    }
}

private struct CorrectionRow: View {
    let entry: LearnedCorrection
    let remove: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .center, spacing: DesktopStyle.actionSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: DesktopStyle.actionSpacing) {
                switch entry.kind {
                case .replacement:
                    heard
                    Image(systemName: "arrow.forward")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    corrected
                case .addition:
                    Text("Add").foregroundStyle(.secondary)
                    corrected
                case .removal:
                    Text("Leave out").foregroundStyle(.secondary)
                    heard
                }
            }
            .font(DesktopStyle.phrase)
            .lineLimit(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(entry.spokenDescription)
            .accessibilityAction(named: "Remove correction", remove)

            if entry.count > 1 {
                Text("\(entry.count)×")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help("Learned \(entry.count) times")
                    .accessibilityHidden(true)
            }
            Button(role: .destructive, action: remove) {
                Label("Remove correction", systemImage: "trash")
            }
            .labelStyle(DesktopActionIcon(highlightColor: DesktopStyle.destructive))
            .buttonStyle(.plain)
            .focused($focused)
            .opacity(hovered || focused ? 1 : 0.55)
            .help("Remove correction")
            .accessibilityLabel("Remove correction: \(entry.spokenDescription)")
        }
        .padding(.vertical, 5)
        .padding(.horizontal, DesktopStyle.inset)
        .background {
            DesktopStyle.surface.fill(hovered ? DesktopStyle.hover : .clear)
        }
        .contentShape(Rectangle())
        .padding(.horizontal, -DesktopStyle.inset)
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Remove Correction", systemImage: "trash", role: .destructive, action: remove)
        }
    }

    private var heard: some View {
        Text(verbatim: entry.heard)
            .strikethrough(color: .secondary.opacity(0.7))
            .foregroundStyle(.secondary)
    }

    private var corrected: some View {
        Text(verbatim: entry.corrected).font(DesktopStyle.fieldLabel)
    }
}
