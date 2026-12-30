import Foundation
import SQLite3

/// A read-only snapshot for the Learning window. No mouth frames are loaded.
struct LearningArchive: Sendable {
    struct Correction: Identifiable, Sendable {
        let id: String
        let phrase: String
        var originals: [String] = []
        var clips = 0
        var pending = 0

        func matches(_ search: String) -> Bool {
            search.isEmpty || id.localizedStandardContains(search)
                || originals.contains { LearningArchive.key($0).localizedStandardContains(search) }
        }
    }

    struct Sentence: Identifiable, Sendable {
        let id: Int
        let phrase: String
        let frames: Int
        var recorded: Bool { frames > 0 }
        var validation: Bool { id.isMultiple(of: 4) }
    }

    struct Recording: Identifiable, Sendable {
        let id: String
        let phrase: String
        let original: String
        let confirmed: Bool
        let pending: Bool
        let createdAt: Date?
        let sessionID: UUID?
        let silent: Bool
        let frames: Int
        var seconds: Double { Double(frames) / 25 }

        func matches(_ search: String) -> Bool {
            search.isEmpty || LearningArchive.key(phrase).localizedStandardContains(search)
                || LearningArchive.key(original).localizedStandardContains(search)
        }
    }

    struct Progress: Sendable {
        let confirmed, corrected, sessions: Int
        let silentFrames, otherFrames, calibrationFrames, validationFrames: Int

        init(recordings: [Recording], calibration: [Sentence]) {
            confirmed = recordings.filter(\.confirmed).count
            corrected = recordings.count - confirmed
            sessions = Set(recordings.compactMap(\.sessionID)).count
            silentFrames = recordings.filter(\.silent).reduce(0) { $0 + $1.frames }
            otherFrames = recordings.reduce(0) { $0 + $1.frames } - silentFrames
            calibrationFrames = calibration.reduce(0) { $0 + $1.frames }
            validationFrames = calibration.filter(\.validation).reduce(0) { $0 + $1.frames }
        }

        var silentSeconds: Double { Double(silentFrames) / 25 }
        var nextGoalMinutes: Int? {
            [5, 15].first { silentFrames < $0 * 60 * 25 }
        }
    }

    /// Metadata only. In particular, the SQLite query requests length(frames)
    /// and the pending queue uses file sizes. Neither path decodes mouth video.
    private struct Feedback {
        let original, phrase: String
        let clip: String?
        let bytes: Int?
        let kind, createdAt, sessionID, mode: String?
        let pending: Bool

        var recording: Recording? {
            guard let clip, !clip.isEmpty, let bytes, bytes.isMultiple(of: MouthClip.frameSize),
                  (5...375).contains(bytes / MouthClip.frameSize) else { return nil }
            let date = createdAt.flatMap {
                (try? Date.ISO8601FormatStyle().parse($0)) ??
                    (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
            }
            return Recording(id: clip, phrase: phrase, original: original, confirmed: kind == "confirmed",
                             pending: pending, createdAt: date, sessionID: sessionID.flatMap(UUID.init(uuidString:)),
                             silent: mode == "silent", frames: bytes / MouthClip.frameSize)
        }
    }

    private(set) var corrections: [Correction] = []
    private(set) var names: [Correction] = []
    private(set) var calibration: [Sentence] = []
    private(set) var recordings: [Recording] = []
    private(set) var progress = Progress(recordings: [], calibration: [])
    private(set) var incomplete = false

    static func key(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func load(store: LearningStore = LearningStore(),
                     trainer: String? = Bundle.main.object(forInfoDictionaryKey: "LipSyncTrainer") as? String)
        -> LearningArchive {
        var archive = LearningArchive()
        let local = store.root.appendingPathComponent("parker")
        let server = trainer.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("server")
        }
        let fallback = server?.appendingPathComponent("data/parker")
        let fm = FileManager.default
        var groups: [String: Int] = [:]
        var feedback: [Feedback] = []
        var sources = [String: Set<String>]()

        func add(_ original: String, _ phrase: String, clip: String? = nil, pending: Bool = false) {
            let label = key(phrase)
            guard !label.isEmpty else { return }
            if groups[label] == nil {
                groups[label] = archive.corrections.count
                archive.corrections.append(Correction(id: label, phrase: phrase))
            }
            guard let index = groups[label] else { return }
            if clip != nil { archive.corrections[index].clips += 1 }
            if pending { archive.corrections[index].pending += 1 }
            let source = key(original)
            if !source.isEmpty, sources[label, default: []].insert(source).inserted {
                archive.corrections[index].originals.append(original)
            }
        }

        // Newest first, mirroring the worker's ordering for relabelled clips.
        // Older pending records have no digest and are counted only as queued.
        let jobs = (try? fm.contentsOfDirectory(at: store.pending, includingPropertiesForKeys: [
            .contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey
        ])) ?? []
        let ordered = jobs.compactMap { url -> (URL, Date)? in
            guard UUID(uuidString: url.lastPathComponent) != nil,
                  let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]),
                  info.isDirectory == true, info.isSymbolicLink != true else { return nil }
            return (url, info.contentModificationDate ?? .distantPast)
        }.sorted { ($0.1, $0.0.lastPathComponent) > ($1.1, $1.0.lastPathComponent) }
        for (job, _) in ordered {
            let metadata = job.appendingPathComponent("metadata.json")
            guard let info = try? metadata.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
                  info.isSymbolicLink != true, let size = info.fileSize, size <= 8192,
                  let data = try? Data(contentsOf: metadata),
                  let row = try? JSONDecoder().decode([String: String].self, from: data),
                  let original = row["original"], let phrase = row["phrase"] else { continue }
            let frames = job.appendingPathComponent("frames.gray")
            let file = try? frames.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            let bytes = file?.isRegularFile == true && file?.isSymbolicLink == false ? file?.fileSize : nil
            feedback.append(Feedback(original: original, phrase: phrase, clip: row["clip"], bytes: bytes,
                                     kind: row["kind"], createdAt: row["createdAt"], sessionID: row["sessionID"],
                                     mode: row["mode"], pending: true))
        }

        let database = local.appendingPathComponent("corrections.sqlite3")
        let source = fm.fileExists(atPath: database.path) ? database : fallback?.appendingPathComponent("corrections.sqlite3")
        if let source, fm.fileExists(atPath: source.path) {
            let complete = readCorrections(source) { feedback.append($0) }
            if !complete { archive.incomplete = true }
        }

        // A saved edit takes precedence over a confirmation of the same capture,
        // including during the overlap between SQLite commit and queue removal.
        let edited = Set(feedback.filter { $0.kind != "confirmed" }.compactMap(\.clip))
        var seen = Set<String>()
        for row in feedback {
            if let clip = row.clip {
                if row.kind == "confirmed" && edited.contains(clip) { continue }
                guard seen.insert(clip).inserted else { continue }
            }
            if let recording = row.recording { archive.recordings.append(recording) }
            if row.kind != "confirmed" { add(row.original, row.phrase, clip: row.clip, pending: row.pending) }
        }

        let dictionary = store.root.deletingLastPathComponent().appendingPathComponent("phrases.json")
        if fm.fileExists(atPath: dictionary.path) {
            do {
                let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: dictionary))
                for (original, phrase) in values.sorted(by: { $0.key < $1.key }) { add(original, phrase) }
            } catch { archive.incomplete = true }
        }

        // Only corrections can introduce names. Unedited confirmations do
        // not supply replacement rules, aliases or vocabulary.
        var nameRows = [String: Int]()
        for row in archive.corrections {
            guard let name = PersonalNames.name(in: row.phrase) else { continue }
            let id = key(name)
            if nameRows[id] == nil {
                nameRows[id] = archive.names.count
                archive.names.append(Correction(id: id, phrase: name))
            }
            guard let index = nameRows[id] else { continue }
            archive.names[index].clips += row.clips
            archive.names[index].pending += row.pending
            archive.names[index].originals.append(row.phrase)
        }

        let prompts = server.flatMap { try? Data(contentsOf: $0.appendingPathComponent("prompts.json")) }
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        let native = fm.fileExists(atPath: local.appendingPathComponent(".calibrated").path) ||
            (0..<24).contains { fm.fileExists(atPath: local.appendingPathComponent(String(format: "%02d.clip", $0)).path) }
        let folder = native ? local : fallback
        for i in 0..<24 {
            let file = folder?.appendingPathComponent(String(format: "%02d.clip", i))
            let label = file.flatMap(readLabel)
            let prompt = prompts.indices.contains(i) ? prompts[i] : "Sentence \(i + 1)"
            archive.calibration.append(Sentence(id: i + 1, phrase: label?.text ?? prompt, frames: label?.frames ?? 0))
        }
        archive.progress = Progress(recordings: archive.recordings, calibration: archive.calibration)
        return archive
    }

    private static func readCorrections(_ url: URL, add: (Feedback) -> Void) -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        sqlite3_busy_timeout(db, 250)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        // The worker migrates older databases only on the next ingest. Support
        // both schemas here without altering the user's database on inspection.
        func column(_ name: String) -> String {
            sqlite3_table_column_metadata(db, nil, "feedback", name, nil, nil, nil, nil, nil) == SQLITE_OK ? name : "NULL"
        }
        let sql = """
            SELECT COALESCE(\(column("original")), source), phrase, clip,
                   CASE WHEN typeof(frames)='blob' THEN length(frames) END,
                   \(column("kind")), \(column("created_at")), \(column("session_id")), \(column("mode"))
            FROM feedback ORDER BY rowid DESC
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        while true {
            let step = sqlite3_step(statement)
            guard step == SQLITE_ROW else { return step == SQLITE_DONE }
            guard let original = text(0), let phrase = text(1), let clip = text(2) else { continue }
            let bytes = sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 3))
            add(Feedback(original: original, phrase: phrase, clip: bytes == nil ? nil : clip, bytes: bytes,
                         kind: text(4), createdAt: text(5), sessionID: text(6), mode: text(7), pending: false))
        }
    }

    /// Only the UTF-8 header precedes the newline. Check the remaining size
    /// via file metadata without reading the video portion of a record.
    private static func readLabel(_ url: URL) -> (text: String, frames: Int)? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var bytes = Data()
        while bytes.count < 1024, let byte = try? handle.read(upToCount: 1)?.first {
            if byte == 10 {
                let remaining = size - bytes.count - 1
                guard !bytes.isEmpty, remaining.isMultiple(of: MouthClip.frameSize),
                      (5...375).contains(remaining / MouthClip.frameSize) else { return nil }
                guard let text = String(data: bytes, encoding: .utf8) else { return nil }
                return (text, remaining / MouthClip.frameSize)
            }
            bytes.append(byte)
        }
        return nil
    }
}
