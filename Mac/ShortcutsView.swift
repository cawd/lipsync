import SwiftUI

private enum ShortcutField: Hashable {
    case phrase(UUID)
    case replacement(UUID)

    var id: UUID {
        switch self {
        case .phrase(let id), .replacement(let id): id
        }
    }
}

@MainActor
struct ShortcutsView: View {
    let preferences: LipPreferences
    @Binding var newShortcut: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.undoManager) private var undoManager
    @State private var pending: PhraseRule?
    @State private var position = ScrollPosition()
    @State private var moreBelow = false
    @FocusState private var focus: ShortcutField?

    private var rows: [PhraseRule] {
        guard let pending else { return preferences.rules }
        return [pending] + preferences.rules
    }

    var body: some View {
        Group {
            if rows.isEmpty {
                empty
            } else {
                list
            }
        }
        .defaultFocus($focus, nil)
        .onChange(of: newShortcut, initial: true) { _, requested in
            guard requested else { return }
            newShortcut = false
            if pending == nil { pending = PhraseRule(phrase: "", expansion: "") }
            focus = pending.map { .phrase($0.id) }
        }
    }

    private var list: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: DesktopStyle.rowSpacing) {
                    header
                    ForEach(rows) { rule in
                        VStack(spacing: DesktopStyle.rowSpacing) {
                            if rule.id != (pending ?? preferences.rules.first)?.id { DesktopStyle.separator }
                            ShortcutRow(rule: rule, preferences: preferences, focus: $focus,
                                        adding: pending?.id == rule.id,
                                        save: save, discard: { pending = nil },
                                        remove: { remove(rule) })
                        }
                        .id(rule.id)
                    }
                }
                .scrollTargetLayout()
                .frame(minHeight: viewport.size.height, alignment: .topLeading)
                .padding(.horizontal, DesktopStyle.inset)
                .background {
                    Button { focus = nil } label: {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityHidden(true)
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: focus)
            }
            .scrollPosition($position)
            .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height - $0.visibleRect.maxY > 1 }
                action: { _, value in moreBelow = value }
            .mask {
                VStack(spacing: 0) {
                    Rectangle()
                    if moreBelow {
                        LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: DesktopStyle.inset)
                    }
                }
            }
            .task(id: focus) {
                guard let focus else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
                    position.scrollTo(id: focus.id)
                }
            }
        }
        .padding(.horizontal, -DesktopStyle.inset)
    }

    private var header: some View {
        HStack {
            Text("Insert a quick replacement.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button("New Shortcut", systemImage: "plus") { newShortcut = true }
                .labelStyle(DesktopActionIcon())
                .buttonStyle(.plain)
                .help("New shortcut (⌘N)")
        }
    }

    private var empty: some View {
        VStack(spacing: DesktopStyle.inset) {
            DesktopEmptyState(icon: "text.badge.plus", title: "Shortcuts",
                              detail: "Turn a short phrase into a longer message.")
            HStack(spacing: DesktopStyle.actionMargin) {
                Button("Try an Example") {
                    guard let example = PhraseRule.examples.first else { return }
                    let rule = PhraseRule(phrase: example.phrase, expansion: example.expansion)
                    pending = rule
                    focus = .replacement(rule.id)
                }
                .foregroundStyle(.secondary)
                Button("New Shortcut", systemImage: "plus") { newShortcut = true }
                    .font(DesktopStyle.fieldLabel)
                    .foregroundStyle(.tint)
                    .help("New shortcut (⌘N)")
            }
            .buttonStyle(.borderless)
            .fixedSize()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func save(_ rule: PhraseRule) {
        if pending?.id == rule.id {
            pending = nil
            preferences.rules.insert(rule, at: 0)
        } else if let index = preferences.rules.firstIndex(where: { $0.id == rule.id }),
                  preferences.rules[index] != rule {
            preferences.rules[index] = rule
        }
    }

    private func remove(_ rule: PhraseRule) {
        guard let index = preferences.rules.firstIndex(where: { $0.id == rule.id }) else { return }
        preferences.rules.remove(at: index)
        undoManager?.registerUndo(withTarget: preferences) { preferences in
            // The user may have reused the phrase since deleting it.
            guard !preferences.rules.contains(where: { $0.id == rule.id }) else { return }
            var restored = rule
            let phrases = Set(preferences.rules.map { PhraseRule.normalized($0.phrase) })
            var suffix = 2
            while phrases.contains(PhraseRule.normalized(restored.phrase)) {
                restored.phrase = "\(rule.phrase) \(suffix)"
                suffix += 1
            }
            preferences.rules.insert(restored, at: min(index, preferences.rules.count))
        }
        undoManager?.setActionName("Delete Shortcut")
    }
}

@MainActor
private struct ShortcutRow: View {
    let rule: PhraseRule
    let preferences: LipPreferences
    let focus: FocusState<ShortcutField?>.Binding
    let adding: Bool
    let save: (PhraseRule) -> Void
    let discard: () -> Void
    let remove: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingEditor = false
    @State private var hovered = false
    @State private var attempted = false
    @State private var draft: PhraseRule

    init(rule: PhraseRule, preferences: LipPreferences, focus: FocusState<ShortcutField?>.Binding,
         adding: Bool, save: @escaping (PhraseRule) -> Void, discard: @escaping () -> Void,
         remove: @escaping () -> Void) {
        self.rule = rule
        self.preferences = preferences
        self.focus = focus
        self.adding = adding
        self.save = save
        self.discard = discard
        self.remove = remove
        _draft = State(initialValue: rule)
    }

    private var editing: Bool { focus.wrappedValue?.id == rule.id }
    private var expanded: Bool { focus.wrappedValue == .replacement(rule.id) }
    private var duplicate: Bool {
        let phrase = PhraseRule.normalized(draft.phrase)
        return preferences.rules.contains { $0.id != rule.id && PhraseRule.normalized($0.phrase) == phrase }
    }
    private var problem: String? {
        if PhraseRule.normalized(draft.phrase).isEmpty { return "Enter a phrase." }
        if duplicate { return "This phrase is already in use." }
        if draft.expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a replacement." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: DesktopStyle.actionSpacing) {
                phrase
                Image(systemName: "arrow.forward")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                replacement
                action
            }
            .textFieldStyle(.plain)
            .font(DesktopStyle.phrase)
            .focusEffectDisabled()
            if attempted || (editing && duplicate), let problem {
                Text(problem)
                    .foregroundStyle(DesktopStyle.destructive)
                    .font(.callout)
            }
        }
        .padding(.vertical, DesktopStyle.rowPadding - 4)
        .padding(.horizontal, DesktopStyle.inset)
        .background { DesktopStyle.surface.fill(editing || hovered ? DesktopStyle.hover : Color.clear) }
        .contentShape(Rectangle())
        .padding(.horizontal, -DesktopStyle.inset)
        .onHover { hovered = $0 }
        .onChange(of: focus.wrappedValue) { old, new in
            if old?.id == rule.id && new?.id != rule.id { finish() }
        }
        .onDisappear { if editing { finish() } }
        .onExitCommand(perform: editing ? { cancel() } : nil)
    }

    private var phrase: some View {
        TextField("Phrase", text: $draft.phrase)
            .font(DesktopStyle.fieldLabel)
            .focused(focus, equals: .phrase(rule.id))
            .containerRelativeFrame(.horizontal, alignment: .leading) { width, _ in
                min(158, width * 0.235)
            }
            .onSubmit {
                if adding && draft.expansion.isEmpty { focus.wrappedValue = .replacement(rule.id) }
                else { submit() }
            }
    }

    private var replacement: some View {
        // The native multiline field scrolls the third line into a two-line
        // frame. Let Text own the preview, truncation and expanding height.
        Text(verbatim: draft.expansion.isEmpty ? "Replacement" : draft.expansion)
            .lineLimit(expanded ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(draft.expansion.isEmpty ? Color(nsColor: .placeholderTextColor) : .secondary)
            .opacity(showingEditor && !draft.expansion.isEmpty ? 0 : 1)
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                TextField("", text: $draft.expansion, axis: .vertical)
                    .accessibilityLabel("Replacement")
                    .focused(focus, equals: .replacement(rule.id))
                    .lineLimit(nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .foregroundColor(showingEditor ? Color.primary : Color.clear)
                    .onSubmit { submit() }
            }
            .clipped()
            .task(id: expanded) {
                // Retract the unabridged text before restoring the ellipsis.
                if !expanded && showingEditor && !reduceMotion {
                    do { try await Task.sleep(for: .milliseconds(165)) } catch { return }
                }
                showingEditor = expanded
            }
    }

    private var action: some View {
        Group {
            if editing || adding || attempted {
                if problem == nil {
                    Button("Save shortcut", systemImage: "checkmark", action: submit)
                        .help("Save shortcut (Return)")
                } else {
                    Button("Cancel changes", systemImage: "xmark", action: cancel)
                        .help("Cancel changes (Esc)")
                }
            } else {
                Button("Delete shortcut", systemImage: "trash", role: .destructive, action: remove)
                    .labelStyle(DesktopActionIcon(highlightColor: DesktopStyle.destructive))
                    .help("Delete shortcut")
                    .opacity(hovered ? 1 : 0)
                    .allowsHitTesting(hovered)
            }
        }
        .labelStyle(DesktopActionIcon())
        .buttonStyle(.plain)
    }

    private func submit() {
        guard problem == nil else { attempted = true; return }
        finish()
        // Don't swap a checkmark for a live delete target mid-double-click.
        hovered = false
        focus.wrappedValue = nil
    }

    private func finish() {
        if adding && draft.phrase.isEmpty && draft.expansion.isEmpty { discard(); return }
        guard problem == nil else { attempted = true; return }
        attempted = false
        draft.phrase = draft.phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        save(draft)
    }

    private func cancel() {
        draft = rule
        attempted = false
        if adding { discard() }
        focus.wrappedValue = nil
    }
}
