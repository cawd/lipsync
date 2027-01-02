import AppKit
import SwiftUI

struct HistoryView: View {
    let session: ReadingSession
    /// The cards that teach a first reading. Nil shows the plain empty state.
    let firstUse: FirstUseStage?
    let shortcut: HoldShortcut?
    let room: CGFloat
    @State private var position = ScrollPosition()
    @State private var visibleTop: CGFloat = 0
    @State private var preservePosition: UUID?
    @State private var nearTop = true
    @State private var moreAbove = false
    @State private var moreBelow = false
    @State private var previousNewest: UUID?
    @State private var landing: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.draftMemory) private var memory

    init(session: ReadingSession, firstUse: FirstUseStage? = nil, shortcut: HoldShortcut? = nil, room: CGFloat = 0) {
        self.session = session
        self.firstUse = firstUse
        self.shortcut = shortcut
        self.room = room
        _previousNewest = State(initialValue: firstUse == .success ? nil : session.history.first?.id)
    }

    /// The first phrase waits here until its success has been shown.
    private var entries: [ReadingSession.HistoryEntry] { firstUse == .success ? [] : session.history }

    // Only a new completion moves the former newest entry into second place.
    private var followsCompletion: Bool {
        !entries.isEmpty && entries.first?.id != previousNewest &&
            entries.dropFirst().first?.id == previousNewest
    }

    private var collapses: Bool { entries.first.map { StatusBoxLayout.collapses($0.text) } ?? false }

    var body: some View {
        VStack(spacing: 0) {
            if let error = session.historyError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            // Keep the destination mounted even for the first handoff.
            timeline
                .background {
                    // Behind the timeline, so the first phrase lands over the cards.
                    if let firstUse {
                        FirstUseView(stage: firstUse, shortcut: shortcut, room: room)
                            .padding(.horizontal, -DesktopStyle.inset)
                            .transition(reduceMotion ? .opacity.animation(SetupMotion.fade)
                                        : .asymmetric(insertion: .identity,
                                                      removal: .opacity.animation(.easeOut(duration: 0.22))))
                    }
                }
                .overlay {
                    if entries.isEmpty && firstUse == nil {
                        DesktopEmptyState(icon: "text.quote", title: "No phrases yet",
                                          detail: "Your last 50 phrases stay on this Mac.")
                            .transition(reduceMotion ? .identity : .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.1)),
                                                       removal: .opacity.animation(.easeOut(duration: 0.14))))
                    }
                }
        }
        .onChange(of: entries) { _, history in
            if history.isEmpty { nearTop = true }
            preservePosition = followsCompletion && !nearTop ? history.first?.id : nil
            landing = followsCompletion && nearTop && !reduceMotion ? history.first?.id : nil
            previousNewest = history.first?.id
        }
        .task(id: landing) {
            guard landing != nil else { return }
            do { try await Task.sleep(for: .seconds(PhraseLift.duration)) } catch { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) { landing = nil }
        }
    }

    private var timeline: some View {
        let newest = followsCompletion && nearTop && !reduceMotion ? entries.first?.id : landing
        let collapses = self.collapses
        let arriving = collapses ? nil : newest
        return ScrollView {
            // An eager stack keeps the incoming row visible on the very
            // first frame as it drops from the reading bar.
            VStack(spacing: DesktopStyle.rowSpacing) {
                ForEach(entries) { entry in
                    HistoryRow(entry: entry, landing: arriving == entry.id, settling: collapses && newest == entry.id,
                               collapsed: { position.scrollTo(id: entry.id, anchor: .top) }) {
                        session.removeHistory(entry)
                    }
                        .background {
                            // Hold the same line in view when a new phrase
                            // arrives while browsing older entries.
                            if entry.id == preservePosition {
                                Color.clear.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                    position.scrollTo(y: visibleTop + height + DesktopStyle.rowSpacing)
                                    preservePosition = nil
                                }
                            }
                        }
                        .transition(.identity)
                        .id(entry.id)
                }
            }
            .scrollTargetLayout()
            .frame(maxWidth: .infinity)
            .padding(.horizontal, DesktopStyle.inset)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.top, for: .sizeChanges)
        .onScrollGeometryChange(for: CGFloat.self) { $0.visibleRect.minY }
            action: { _, value in
                visibleTop = value
                moreAbove = value > 1
            }
        .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height - $0.visibleRect.maxY > 1 }
            action: { _, value in moreBelow = value }
        // Draft height, animation and insertions can all change the visible
        // rectangle. Only browsing older phrases should pause auto-follow.
        .onScrollPhaseChange { old, new, context in
            if new == .interacting {
                nearTop = false
            } else if new == .idle && old != .animating {
                nearTop = context.geometry.visibleRect.minY <= 1
            }
        }
        // Let just the arriving row cross the top edge from the draft.
        .scrollClipDisabled()
        .mask {
            VStack(spacing: 0) {
                if moreAbove && arriving == nil {
                    LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                        .frame(height: 10)
                }
                Rectangle()
                if moreBelow {
                    LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: DesktopStyle.inset)
                }
            }
            .padding(.top, arriving != nil ? -((memory?.height ?? DesktopStyle.plateHeight) + DesktopStyle.plateSpacing) : 0)
            .transaction { $0.animation = nil }
        }
        .padding(.horizontal, -DesktopStyle.inset)
        .transaction { if !nearTop { $0.animation = nil } }
    }
}

private struct HistoryRow: View {
    let entry: ReadingSession.HistoryEntry
    let landing: Bool
    let settling: Bool
    let collapsed: () -> Void
    let remove: () -> Void
    private let preview: String?
    @State private var hovered = false
    @State private var copied = false
    @State private var blocks: [Substring]?

    init(entry: ReadingSession.HistoryEntry, landing: Bool, settling: Bool, collapsed: @escaping () -> Void,
         remove: @escaping () -> Void) {
        self.entry = entry
        self.landing = landing
        self.settling = settling
        self.collapsed = collapsed
        self.remove = remove
        preview = LongText.preview(entry.text, limit: StatusBoxLayout.previewLimit, keep: 450)
    }

    private var timestamp: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(entry.date) {
            return entry.date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDate(entry.date, equalTo: .now, toGranularity: .year) {
            return entry.date.formatted(.dateTime.month(.abbreviated).day())
        }
        return entry.date.formatted(date: .abbreviated, time: .omitted)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesktopStyle.actionMargin) {
            if let preview {
                VStack(alignment: .leading, spacing: 6) {
                    if let blocks {
                        // Lay out only the visible part of a very long entry.
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(blocks.indices, id: \.self) { phrase(String(blocks[$0])) }
                        }
                    } else {
                        phrase(preview)
                    }
                    Button(blocks == nil ? "Show more" : "Show less", action: toggle)
                        .buttonStyle(.borderless)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .opacity(landing ? 0 : 1)
                }
            } else {
                phrase(entry.text)
            }
            Text(timestamp)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityLabel(entry.date.formatted())
                .help(entry.date.formatted())
                .opacity(hovered || copied ? 0 : 1)
                .frame(minWidth: DesktopStyle.actionWidth, alignment: .trailing)
                .overlay(alignment: .trailing) {
                    if hovered || copied { actions }
                }
                .opacity(landing ? 0 : 1)
        }
        .padding(.vertical, DesktopStyle.rowPadding)
        .padding(.horizontal, DesktopStyle.inset)
        .background {
            if hovered && !landing {
                DesktopStyle.surface.fill(DesktopStyle.hover)
            }
        }
        .modifier(PhraseLift(landing: landing))
        .modifier(PhraseSettle(settling: settling))
        .contentShape(Rectangle())
        .padding(.horizontal, -DesktopStyle.inset)
        .accessibilityElement(children: .contain)
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Copy Phrase", systemImage: "doc.on.doc", action: copy)
            if preview != nil {
                Button(blocks == nil ? "Show More" : "Show Less",
                       systemImage: blocks == nil ? "chevron.down" : "chevron.up", action: toggle)
            }
            Button("Remove Phrase", systemImage: "trash", role: .destructive, action: remove)
        }
    }

    private func phrase(_ text: String) -> some View {
        Text(verbatim: text)
            .font(DesktopStyle.phrase)
            .textSelection(.enabled)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAction(named: "Copy phrase", copy)
            .accessibilityAction(named: "Remove phrase", remove)
    }

    private func toggle() {
        if blocks == nil {
            blocks = LongText.blocks(entry.text, size: 2000)
        } else {
            blocks = nil
            collapsed()
        }
    }

    private var actions: some View {
        HStack(spacing: DesktopStyle.actionSpacing) {
            Button(action: copy) {
                Label("Copy phrase", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .labelStyle(DesktopActionIcon())
            .help(copied ? "Copied" : "Copy phrase")
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                copied = false
            }
            Button(role: .destructive, action: remove) {
                Label("Remove phrase", systemImage: "trash")
            }
            .labelStyle(DesktopActionIcon(highlightColor: DesktopStyle.destructive))
            .help("Remove phrase")
        }
        .buttonStyle(.plain)
    }

    private func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copied = pasteboard.setString(entry.text, forType: .string)
    }
}
