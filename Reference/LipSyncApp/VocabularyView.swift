import SwiftUI
import LipSyncShared

struct VocabularyView: View {
    @Environment(\.scenePhase) private var scene
    @State private var words: [String] = []
    @State private var draft = ""
    @State private var failure: String?
    @State private var observer: AnyObject?

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("Name, word or short phrase", text: $draft)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.done)
                        .onSubmit(add)
                    Button("Add", action: add)
                        .buttonStyle(.borderless)
                        .disabled(candidate == nil || failure != nil)
                }
            } footer: {
                Text(guidance)
            }

            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.circle")
                    Button("Try again", action: refresh)
                }
            } else {
                Section {
                    if words.isEmpty {
                        Text("You can also import words from the LipSync keyboard.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(words, id: \.self) { word in
                            Text(verbatim: word)
                        }
                        .onDelete { [words] offsets in
                            // Resolve the selection against the displayed list, even if the keyboard just imported words.
                            delete(Set(offsets.map { words[$0] }))
                        }
                    }
                } header: {
                    Text("Saved on this iPhone · \(words.count) / \(KeyboardVocabulary.limit)")
                } footer: {
                    Text("Only the reader on this iPhone uses hints to choose the final text. Vocabulary stores no audio and doesn’t sync across devices.")
                }
            }
        }
        .navigationTitle("Vocabulary")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !words.isEmpty && failure == nil {
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: scene) { _, phase in
            if phase == .active { refresh() }
        }
        .onDisappear { observer = nil }
    }

    private var candidate: String? {
        guard words.count < KeyboardVocabulary.limit,
              let word = KeyboardVocabulary.normalized(draft),
              !words.contains(where: { $0.lowercased() == word.lowercased() }) else { return nil }
        return word
    }

    private var guidance: String {
        if words.count >= KeyboardVocabulary.limit { return "Swipe left to delete an entry before adding another." }
        if !draft.isEmpty && KeyboardVocabulary.normalized(draft) == nil {
            return "Use English letters, up to 6 words and 64 characters."
        }
        if !draft.isEmpty && candidate == nil { return "Already saved." }
        return "Add names and phrases that LipSync often misses."
    }

    private func refresh() {
        do {
            let vocabulary = try KeyboardVocabulary()
            if observer == nil { observer = vocabulary.observe(refresh) }
            words = try vocabulary.load()
            failure = nil
        } catch {
            failure = "Can’t open vocabulary. Check the App Group for LipSync and its keyboard."
        }
    }

    private func add() {
        guard failure == nil, let word = candidate else { return }
        do {
            words = try KeyboardVocabulary().update { current in
                guard current.count < KeyboardVocabulary.limit,
                      !current.contains(where: { $0.lowercased() == word.lowercased() }) else { return }
                current.append(word)
            }
            if words.contains(word) { draft = "" }
        } catch {
            failure = "Couldn’t save this entry. Your text is still here."
        }
    }

    private func delete(_ removed: Set<String>) {
        do {
            words = try KeyboardVocabulary().update { current in
                current.removeAll { removed.contains($0) }
            }
        } catch {
            failure = "Couldn’t delete the selected entries."
        }
    }
}
