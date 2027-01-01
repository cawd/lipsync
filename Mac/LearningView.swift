import SwiftUI

/// The Self improvement switch and every example LipSync remembers.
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
            return "Off. LipSync keeps these examples but won’t use them until you turn this on."
        }
        return "LipSync remembers how you mouth these words and favors them only when it sees similar movement again."
    }

    @ViewBuilder private var content: some View {
        if !library.entries.isEmpty {
            CorrectionListView(
                entries: library.entries,
                onRemove: { library.remove($0) },
                onClear: { library.clear() })
        } else if library.loaded {
            DesktopEmptyState(icon: "graduationcap", title: "Nothing learned yet",
                              detail: preferences.selfImprovement
                                  ? "When LipSync is unsure, fix the phrase beside the pill. The words it learns appear here and stay on this Mac."
                                  : "Turn on Self improvement to teach LipSync how you mouth words. Examples stay on this Mac.")
                .frame(maxWidth: 340)
        } else if library.error == nil {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Loading examples")
        } else {
            Color.clear
        }
    }
}

/// Remembered examples, most recently taught first.
private struct CorrectionListView: View {
    let entries: [CorrectionRecord]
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
        .alert("Forget everything LipSync learned?", isPresented: $confirmingClear) {
            Button("Forget All", role: .destructive, action: onClear)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes every example saved on this Mac.")
        }
    }

    private var header: some View {
        HStack {
            Text(CorrectionRecord.summary(entries.count))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button("Forget All", role: .destructive) { confirmingClear = true }
                .buttonStyle(.plain)
                .font(.callout)
                .fixedSize()
                .modifier(DesktopActionAppearance(highlightColor: DesktopStyle.destructive,
                                                  idleColor: DesktopStyle.destructive.opacity(0.82)))
                .accessibilityLabel("Forget all examples")
        }
        .frame(minHeight: DesktopStyle.iconSize)
    }
}

private struct CorrectionRow: View {
    let entry: CorrectionRecord
    let remove: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .center, spacing: DesktopStyle.actionSpacing) {
            VStack(alignment: .leading, spacing: 3) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: DesktopStyle.actionSpacing) {
                        title
                        origin
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        title
                        origin
                    }
                }
                if let sentence = entry.sentence {
                    Text(attributed(sentence))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .help(sentence.text)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(entry.spokenDescription)
            .accessibilityAction(named: "Forget example", remove)

            if let taught = entry.taught {
                Text(taught)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help("Times you corrected or confirmed this")
                    .accessibilityHidden(true)
            }
            Button(role: .destructive, action: remove) {
                Label("Forget example", systemImage: "trash")
            }
            .labelStyle(DesktopActionIcon(highlightColor: DesktopStyle.destructive))
            .buttonStyle(.plain)
            .focused($focused)
            .opacity(hovered || focused ? 1 : 0.55)
            .help("Forget this example")
            .accessibilityLabel("Forget \(entry.title)")
        }
        .padding(.vertical, 8)
        .padding(.horizontal, DesktopStyle.inset)
        .background {
            DesktopStyle.surface.fill(hovered ? DesktopStyle.hover : .clear)
        }
        .contentShape(Rectangle())
        .padding(.horizontal, -DesktopStyle.inset)
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Forget Example", systemImage: "trash", role: .destructive, action: remove)
        }
    }

    private var title: some View {
        Text(verbatim: entry.title).font(DesktopStyle.fieldLabel)
    }

    private var origin: some View {
        Text(verbatim: entry.origin).font(.caption).foregroundStyle(.secondary)
    }

    private func attributed(_ sentence: CorrectionRecord.Sentence) -> AttributedString {
        var span = AttributedString(sentence.span)
        span.foregroundColor = .primary
        span.font = .callout.weight(.medium)
        return AttributedString(sentence.lead) + span + AttributedString(sentence.trail)
    }
}
