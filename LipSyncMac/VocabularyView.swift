import AppKit
import SwiftUI

/// The system dictionary is accessed only in the explicit review action.
/// Shortcut keys and unselected expansions never enter the vocabulary store.
struct VocabularyView: View {
    @Binding var search: String
    @Binding var count: Int
    let revision: Int
    private let store = PersonalVocabulary()
    @State private var entries: [VocabularyEntry] = []
    @State private var draft = ""
    @State private var error: String?
    @State private var review: ReplacementReview?
    @State private var removal: VocabularyEntry?

    private var saved: [VocabularyEntry] { entries.filter { $0.source != "Correction" } }
    private var remaining: Int { max(0, PersonalVocabulary.limit - saved.count) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    TextField("Add a word, name or short phrase", text: $draft)
                        .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                        .onSubmit { addDraft() }
                    Button("Add") { addDraft() }
                        .disabled(draft.isEmpty || remaining == 0)
                    Button("Review Text Replacements…") { reviewReplacements() }
                        .disabled(remaining == 0)
                        .help("Preview your Mac’s replacement phrases locally and choose which to add.")
                }
                .controlSize(.large)
                .padding(.top, 18)
                Text(remaining == 0
                     ? "Remove a saved hint to make room for another."
                     : "Use up to six English words per hint. Only replacements you select are saved in LipSync.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
                }
                let explicit = filtered(saved)
                let automatic = filtered(entries.filter { $0.source == "Correction" })
                if !search.isEmpty && explicit.isEmpty && automatic.isEmpty {
                    ContentUnavailableView.search(text: search).padding(.vertical, 24)
                } else {
                    if search.isEmpty || !explicit.isEmpty {
                        heading("Saved hints", detail: "\(saved.count) of \(PersonalVocabulary.limit)")
                        if explicit.isEmpty { empty("Add a hint for words LipSync often misreads.") }
                        rows(explicit, automatic: false)
                    }
                    if search.isEmpty || !automatic.isEmpty {
                        heading("From corrections", detail: "Automatic")
                        if automatic.isEmpty {
                            empty("Hints from your saved corrections will appear here.")
                        } else {
                            rows(automatic, automatic: true)
                            Text("Muting keeps the correction. Add the hint manually to use it again.")
                                .font(.callout).foregroundStyle(.secondary).padding(.top, 8)
                        }
                    }
                }
            }
            .padding(.horizontal, 22).padding(.bottom, 22)
        }
        .onChange(of: revision, initial: true) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .vocabularyChanged)
            .receive(on: RunLoop.main)) { _ in reload() }
        .sheet(item: $review) { batch in
            ReplacementPicker(batch: batch) { texts in
                try add(texts, source: "Text replacement")
            }
        }
        .alert("Remove this hint?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { entry in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { remove(entry) }
        } message: { entry in
            Text("“\(entry.text)” will be removed from LipSync’s vocabulary on this Mac.")
        }
    }

    private func heading(_ title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            Spacer()
            Text(detail).font(.callout).monospacedDigit().foregroundStyle(.secondary)
        }.padding(.top, 24).padding(.bottom, 9)
    }

    private func empty(_ message: String) -> some View {
        Text(message).font(.callout).foregroundStyle(.secondary)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func rows(_ items: [VocabularyEntry], automatic: Bool) -> some View {
        ForEach(items, id: \.id) { entry in
            Divider()
            HStack(spacing: 12) {
                Text(entry.text).font(.system(size: 14, weight: .medium))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if !automatic {
                    Text(entry.source).font(.callout).foregroundStyle(.secondary)
                }
                Button(automatic ? "Mute" : "Remove") {
                    if automatic { remove(entry) } else { removal = entry }
                }
                .controlSize(.small).accessibilityLabel("\(automatic ? "Mute" : "Remove") \(entry.text)")
            }.padding(.vertical, 10)
        }
    }

    private func filtered(_ values: [VocabularyEntry]) -> [VocabularyEntry] {
        values.filter { search.isEmpty || $0.text.localizedStandardContains(search)
            || $0.source.localizedStandardContains(search) }
    }

    private func reload() {
        do {
            entries = try store.entries()
            count = entries.count
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func addDraft() {
        guard remaining > 0, !draft.isEmpty else { return }
        guard let text = PersonalVocabulary.clean(draft) else {
            error = "Use one to six English words, up to 64 characters, without numbers or links."
            return
        }
        do {
            try add([text], source: "Manual")
            draft = ""
        } catch { self.error = error.localizedDescription }
    }

    private func add(_ texts: [String], source: String) throws {
        try store.add(texts, source: source)
        search = ""
        NotificationCenter.default.post(name: .vocabularyChanged, object: nil)
    }

    private func remove(_ entry: VocabularyEntry) {
        do {
            try store.remove(entry)
            NotificationCenter.default.post(name: .vocabularyChanged, object: nil)
        } catch { self.error = error.localizedDescription }
    }

    private func reviewReplacements() {
        let expansions = NSSpellChecker.shared.userReplacementsDictionary.values
        var seen = Set(saved.map { $0.text.lowercased() })
        let options = expansions.compactMap(PersonalVocabulary.clean)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .filter { seen.insert($0.lowercased()).inserted }
        review = ReplacementReview(options: options, capacity: remaining)
    }
}

private struct ReplacementReview: Identifiable {
    let id = UUID()
    let options: [String]
    let capacity: Int
}

private struct ReplacementPicker: View {
    let batch: ReplacementReview
    let save: ([String]) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var query = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Text replacements").font(.title2.weight(.semibold))
            Text("Preview eligible phrases from your Mac. LipSync saves only the phrases you select. Your shortcuts stay unchanged.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if batch.options.isEmpty {
                ContentUnavailableView("No new phrases", systemImage: "text.badge.checkmark",
                    description: Text("Eligible phrases contain up to six English words, without links or numbers."))
            } else {
                TextField("Filter phrases", text: $query).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                let visible = batch.options.filter { query.isEmpty || $0.localizedStandardContains(query) }
                if visible.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    List(visible, id: \.self) { text in
                        Toggle(text, isOn: Binding(
                            get: { selected.contains(text) },
                            set: { include in
                                if include { selected.insert(text) } else { selected.remove(text) }
                            }))
                            .toggleStyle(.checkbox)
                            .disabled(!selected.contains(text) && selected.count >= batch.capacity)
                            .padding(.vertical, 3)
                    }
                    .listStyle(.inset).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            if let error {
                Text(error).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("\(selected.count) of \(batch.capacity) selected")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Selected") {
                    do {
                        try save(batch.options.filter(selected.contains))
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction).disabled(selected.isEmpty)
            }
        }
        .padding(22).frame(width: 470, height: 440)
    }
}
