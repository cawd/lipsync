import AppKit
import SwiftUI

@MainActor
final class LearningWindow: NSWindowController, NSWindowDelegate {
    private let library = LearningLibrary()
    private weak var practice: Practice?

    init(session: Session) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 590),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "LipSync Learning"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 540, height: 390)
        window.delegate = self
        practice = session.practice
        session.practice.window = window
        let host = NSHostingView(rootView: LearningContent(session: session, library: library))
        host.sizingOptions = []
        window.contentView = host
        window.center()
        window.setFrameAutosaveName("LipSyncLearning")
    }

    required init?(coder: NSCoder) { return nil }

    func present() {
        library.visible = true
        library.reload()
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) { practice?.cancel() }

    func windowWillClose(_ notification: Notification) {
        library.close()
    }
}

@MainActor
private final class LearningLibrary: ObservableObject {
    @Published private(set) var archive: LearningArchive?
    private(set) var revision = 0
    private var work: Task<Void, Never>?
    var visible = false

    func reload() {
        guard visible else { return }
        work?.cancel()
        work = Task {
            // A correction can publish a transcript and a training update in
            // the same turn. Read a single consistent snapshot off the UI thread.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let snapshot = await Task.detached(priority: .utility) { LearningArchive.load() }.value
            guard !Task.isCancelled else { return }
            revision += 1
            archive = snapshot
        }
    }

    func close() {
        visible = false
        work?.cancel()
        archive = nil
    }
}

private struct LearningContent: View {
    private enum Section: String, CaseIterable {
        case corrections = "Corrections", names = "Names", vocabulary = "Vocabulary"
        case recordings = "Recordings", calibration = "Calibration", practice = "Practice"

        var placeholder: String {
            switch self {
            case .corrections: "Search phrases"
            case .names: "Search names"
            case .vocabulary: "Search vocabulary"
            case .recordings: "Search recordings"
            case .calibration: "Search sentences"
            case .practice: ""
            }
        }
    }

    @ObservedObject var session: Session
    @ObservedObject var library: LearningLibrary
    @State private var section = Section.corrections
    @State private var search = ""
    @State private var vocabularyCount = 0
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        sections
                        Spacer(minLength: 0)
                        if section != .practice { searchField.frame(minWidth: 168, maxWidth: 260) }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        sections
                        if section != .practice { searchField }
                    }
                }
                if section != .practice, let learning = session.learning {
                    HStack(spacing: 12) {
                        if learning.running {
                            ProgressView().controlSize(.small).frame(width: 20)
                        } else {
                            Image(systemName: learning.retry ? "exclamationmark.circle" : "waveform")
                                .font(.system(size: 16)).frame(width: 20)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(learning.title).fontWeight(.medium)
                            if !learning.detail.isEmpty {
                                Text(learning.detail).foregroundStyle(.secondary)
                                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        if learning.retry && !learning.running {
                            Button("Retry") { session.train() }
                        }
                    }
                }
                if library.archive?.incomplete == true {
                    Label("Some saved corrections couldn’t be read. Try refreshing.", systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 18)
            Divider()
            Group {
                if let archive = library.archive {
                    switch section {
                    case .practice: PracticePane(practice: session.practice, shortcut: session.shortcut)
                    case .calibration: sentences(archive)
                    case .corrections: corrections(archive.corrections)
                    case .names: corrections(archive.names)
                    case .vocabulary:
                        VocabularyView(search: $search, count: $vocabularyCount, revision: library.revision)
                    case .recordings: RecordingsView(archive: archive, search: search)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            Divider()
            HStack {
                if let archive = library.archive {
                    Text(summary(archive)).monospacedDigit()
                }
                Spacer()
                if section == .recordings, let archive = library.archive,
                   !archive.recordings.isEmpty, archive.calibration.allSatisfy(\.recorded) {
                    Button("Optimize") { session.train(optimize: true) }
                        .disabled(session.learning?.running == true || session.busy)
                        .help("Try a new fit using complete phrases on this Mac. Keep it only if it beats the current reader on reserved phrases.")
                }
                Button { library.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).help("Refresh").accessibilityLabel("Refresh")
                    .keyboardShortcut("r", modifiers: .command)
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 22).padding(.vertical, 10)
        }
        .tint(.primary)
        .onReceive(session.$learning) { _ in library.reload() }
        .onReceive(session.$last) { result in
            if result?.original != nil { library.reload() }
        }
    }

    private var sections: some View {
        Picker("Library", selection: $section) {
            ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
        .onChange(of: section) { search = "" }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(section.placeholder, text: $search)
                .textFieldStyle(.plain).focused($searching)
            if !search.isEmpty {
                Button { search = ""; searching = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 9).frame(height: 28)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(.primary.opacity(searching ? 0.38 : 0.09)))
        .onTapGesture { searching = true }
    }

    @ViewBuilder
    private func corrections(_ entries: [LearningArchive.Correction]) -> some View {
        let key = LearningArchive.key(search)
        let rows = entries.filter { $0.matches(key) }
        if entries.isEmpty && section == .names {
            ContentUnavailableView("No introductions saved", systemImage: "person.crop.circle",
                description: Text("Save a correction ending in “my name is” followed by your name."))
        } else if entries.isEmpty {
            ContentUnavailableView("No corrections yet", systemImage: "text.bubble",
                description: Text("After a hold, choose Edit and then Save & Learn to add a phrase."))
        } else if rows.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        CorrectionRow(row: row)
                        if row.id != rows.last?.id { Divider() }
                    }
                }.padding(.horizontal, 22)
            }
        }
    }

    @ViewBuilder
    private func sentences(_ archive: LearningArchive) -> some View {
        let key = LearningArchive.key(search)
        let rows = archive.calibration.filter { key.isEmpty || LearningArchive.key($0.phrase).localizedStandardContains(key) }
        if rows.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text("Training clips adapt the model. Validation clips stay separate to check accuracy.")
                        .font(.callout).foregroundStyle(.secondary).padding(.vertical, 16)
                    Divider()
                    ForEach(rows) { sentence in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(String(format: "%02d", sentence.id)).monospacedDigit().foregroundStyle(.tertiary)
                            Text(sentence.phrase).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            if !sentence.recorded {
                                Text("Missing").foregroundStyle(.secondary).font(.caption)
                            }
                            Text(sentence.validation ? "Validation" : "Training")
                                .font(.callout).foregroundStyle(sentence.validation ? .primary : .secondary)
                                .frame(width: 72, alignment: .trailing)
                        }.padding(.vertical, 12)
                        if sentence.id != rows.last?.id { Divider() }
                    }
                }.padding(.horizontal, 22)
            }
        }
    }

    private func summary(_ archive: LearningArchive) -> String {
        if section == .practice { return "Silent practice  ·  On this Mac" }
        if section == .vocabulary {
            return "\(vocabularyCount) active \(vocabularyCount == 1 ? "hint" : "hints")  ·  On this Mac"
        }
        if section == .recordings {
            let count = archive.recordings.count
            return "\(count) \(count == 1 ? "recording" : "recordings")  ·  On this Mac"
        }
        if section == .calibration {
            let saved = archive.calibration.filter(\.recorded)
            let heldOut = saved.filter(\.validation).count
            return "\(saved.count) of 24 recorded  ·  \(saved.count - heldOut) training  ·  \(heldOut) validation"
        }
        let rows = section == .names ? archive.names : archive.corrections
        let noun = section == .names ? "name" : "phrase"
        let clips = rows.reduce(0) { $0 + $1.clips }
        return "\(rows.count) saved \(noun)\(rows.count == 1 ? "" : "s")  ·  \(clips) \(clips == 1 ? "clip" : "clips")  ·  On this Mac"
    }
}

private struct CorrectionRow: View {
    let row: LearningArchive.Correction
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(row.phrase).font(.system(size: 15, weight: .medium))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if !row.originals.isEmpty {
                    Text("From “" + row.originals.joined(separator: "”  ·  “") + "”")
                        .font(.callout).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 4) {
                if row.clips > 0 {
                    Text("\(row.clips) \(row.clips == 1 ? "clip" : "clips")")
                } else if row.pending == 0 {
                    Text("Text only")
                }
                if row.pending > 0 { Text("\(row.pending) queued") }
            }.font(.callout).monospacedDigit().foregroundStyle(.secondary)
            Button {
                let board = NSPasteboard.general
                board.prepareForNewContents(with: .currentHostOnly)
                copied = board.setString(row.phrase, forType: .string)
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .frame(width: 22, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help(copied ? "Copied" : "Copy phrase").accessibilityLabel("Copy phrase")
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled { copied = false }
            }
        }.padding(.vertical, 15)
    }
}
