import AppKit
import SwiftUI

/// Word spans LipSync has learned from corrections, newest first.
/// Flows inside the scrolling Settings page, revealing older rows on request.
struct CorrectionListView: View {
    private let entries: [LearnedCorrection]
    private let total: Int
    private let onRemove: (String) -> Void
    private let onClear: () -> Void
    @State private var confirmingClear = false
    @State private var limit = LearnedCorrection.pageSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(entries: [LearnedCorrection], total: Int, onRemove: @escaping (String) -> Void, onClear: @escaping () -> Void) {
        self.entries = entries
        self.total = max(total, entries.count)
        self.onRemove = onRemove
        self.onClear = onClear
    }

    var body: some View {
        Group {
            if total == 0 {
                Label("No corrections yet", systemImage: "text.badge.checkmark")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: DesktopStyle.iconSize, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    rows
                    if entries.count > limit {
                        DesktopStyle.separator
                        Button("Show More") { limit += LearnedCorrection.pageSize }
                            .buttonStyle(.plain)
                            .font(.callout)
                            .modifier(DesktopActionAppearance())
                            .frame(maxWidth: .infinity, minHeight: DesktopStyle.iconSize, alignment: .leading)
                            .accessibilityLabel("Show more corrections")
                    }
                }
            }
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
            Text(LearnedCorrection.summary(shown: entries.count, total: total))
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

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(entries.prefix(limit)) { entry in
                DesktopStyle.separator
                CorrectionRow(entry: entry) { onRemove(entry.id) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: entries)
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: limit)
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
            .font(.body)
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
            .labelStyle(DesktopActionIcon(highlightColor: .red))
            .buttonStyle(.plain)
            .focused($focused)
            .opacity(hovered || focused ? 1 : 0.55)
            .help("Remove correction")
            .accessibilityLabel("Remove correction: \(entry.spokenDescription)")
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 8)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovered ? DesktopStyle.hover : .clear)
        }
        .contentShape(Rectangle())
        .padding(.horizontal, -8)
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
