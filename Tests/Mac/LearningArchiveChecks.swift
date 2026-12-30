import Foundation
import SQLite3

/// Isolated fixture. No live correction database, model, UI or clipboard.
@main
struct LearningArchiveChecks {
    static func main() throws {
        let fm = FileManager.default
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let store = LearningStore(root: root.appendingPathComponent("Learning"))
        let trainer = root.appendingPathComponent("scripts/mac-learn.sh").path
        let seed = root.appendingPathComponent("server/data/parker")
        try fm.createDirectory(at: seed, withIntermediateDirectories: true)
        try database(seed) { execute in
            execute("INSERT INTO feedback VALUES ('seed', 'initial', 'From seed', zeroblob(1))")
        }
        let empty = LearningArchive.load(store: store, trainer: nil)
        precondition(empty.corrections.isEmpty && empty.calibration.count == 24)
        let seeded = LearningArchive.load(store: store, trainer: trainer)
        precondition(seeded.corrections.map(\.phrase) == ["From seed"])

        let native = store.root.appendingPathComponent("parker")
        try fm.createDirectory(at: native, withIntermediateDirectories: true)
        try database(native) { execute in
            execute("INSERT INTO feedback VALUES ('a', 'old', 'Old target', zeroblob(1))")
            execute("INSERT INTO feedback VALUES ('b', 'wrong', 'my name is Jordan Lake.', zeroblob(1))")
            execute("INSERT INTO feedback VALUES ('c', 'incorrect', 'MY NAME IS JORDAN LAKE!', zeroblob(1))")
            execute("INSERT INTO feedback VALUES ('text:d', 'my name is Pat', 'Text only', NULL)")
        }
        let url = native.appendingPathComponent("corrections.sqlite3")
        let before = try Data(contentsOf: url)
        let job = store.pending.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: job, withIntermediateDirectories: true)
        let pending = ["original": "missed", "phrase": "Hello, my name is Jordan Lake.", "clip": "a"]
        try JSONEncoder().encode(pending).write(to: job.appendingPathComponent("metadata.json"))
        let dictionary = ["Wrong!": "My name is Jordan Lake", "extra": "MY NAME IS JORDAN LAKE", "words": "Dictionary only"]
        try JSONEncoder().encode(dictionary).write(to: root.appendingPathComponent("phrases.json"))
        for index in 0..<24 {
            var record = Data("Calibration \(index)\n".utf8)
            record.append(Data(repeating: 23, count: 5 * MouthClip.frameSize))
            try record.write(to: native.appendingPathComponent(String(format: "%02d.clip", index)))
        }
        let archive = LearningArchive.load(store: store, trainer: trainer)
        precondition(!archive.incomplete)
        precondition(archive.corrections.count == 4)
        precondition(archive.corrections.first?.pending == 1)
        let merged = archive.corrections.first { $0.id == "my name is jordan lake" }
        precondition(merged?.clips == 2 && merged?.originals.count == 3)
        precondition(merged?.matches("extra") == true && merged?.matches("jordan") == true)
        precondition(archive.corrections.filter { $0.clips == 0 }.count == 2)
        precondition(archive.names.count == 1 && archive.names.first?.clips == 3)
        precondition(archive.names.first?.pending == 1 && archive.names.first?.originals.count == 2)
        precondition(archive.calibration.filter(\.recorded).count == 24)
        precondition(archive.calibration.filter(\.validation).map(\.id) == [4, 8, 12, 16, 20, 24])
        precondition(archive.calibration.last?.phrase == "Calibration 23")
        precondition(archive.progress.calibrationFrames == 120 && archive.progress.validationFrames == 30)
        precondition(archive.progress.silentFrames == 0 && archive.recordings.isEmpty)
        let after = try Data(contentsOf: url)
        precondition(after == before)
        try checkRecordings(in: root.appendingPathComponent("isolated"))
        checkMilestones()
        print("Learning archive checks passed")
    }

    private static func checkRecordings(in root: URL) throws {
        let store = LearningStore(root: root.appendingPathComponent("Learning"))
        let native = store.root.appendingPathComponent("parker")
        try FileManager.default.createDirectory(at: native, withIntermediateDirectories: true)
        let session = UUID().uuidString
        let second = UUID().uuidString
        let frame = MouthClip.frameSize
        try database(native) { execute in
            execute("INSERT INTO feedback VALUES ('old','before','Legacy',zeroblob(\(25 * frame)))")
            execute("ALTER TABLE feedback ADD COLUMN kind TEXT NOT NULL DEFAULT 'corrected'")
            for column in ["created_at", "session_id", "mode", "original"] {
                execute("ALTER TABLE feedback ADD COLUMN \(column) TEXT")
            }
            execute("""
                INSERT INTO feedback VALUES
                ('verified','my name is pat','My name is Pat.',zeroblob(\(28 * frame)),'confirmed',
                 '2026-12-25T12:05:06.123Z','\(session.lowercased())','silent','My name is Pat.'),
                ('edited','first','Revised',zeroblob(\(47 * frame)),'corrected',
                 '2026-12-25T12:05:20Z','\(session)','silent','First!'),
                ('relabel','wrong','Wrong',zeroblob(\(50 * frame)),'confirmed',NULL,NULL,'silent','Wrong'),
                ('bad','invalid','Invalid',zeroblob(1),'confirmed',NULL,NULL,'silent','Invalid'),
                ('alias','source','Text alias',NULL,'corrected',NULL,NULL,'silent','Source')
                """)
        }
        let databaseURL = native.appendingPathComponent("corrections.sqlite3")
        let before = try Data(contentsOf: databaseURL)
        let imported = LearningArchive.load(store: store, trainer: nil)
        precondition(imported.progress.corrected == 2 && imported.progress.confirmed == 2)
        precondition(imported.progress.silentFrames == 125 && imported.progress.otherFrames == 25)
        precondition(imported.progress.sessions == 1)
        precondition(imported.recordings.first(where: { $0.id == "verified" })?.createdAt != nil)
        precondition(imported.recordings.first(where: { $0.id == "edited" })?.original == "First!")
        precondition(imported.names.isEmpty && imported.corrections.count == 3)

        func queue(_ clip: String, _ kind: String, _ phrase: String, _ count: Int) throws {
            let job = store.pending.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
            let metadata = ["clip": clip, "kind": kind, "original": kind == "confirmed" ? phrase : "Wrong",
                            "phrase": phrase, "createdAt": "2026-12-25T12:08:12Z",
                            "sessionID": second, "mode": "silent"]
            try JSONEncoder().encode(metadata).write(to: job.appendingPathComponent("metadata.json"))
            try Data(repeating: 1, count: count * frame).write(to: job.appendingPathComponent("frames.gray"))
        }
        try queue("edited", "confirmed", "First!", 47)
        try queue("relabel", "corrected", "New label", 50)
        try queue("extra", "confirmed", "My name is Robin.", 7)
        let archive = LearningArchive.load(store: store, trainer: nil)
        precondition(!archive.incomplete && archive.names.isEmpty)
        precondition(archive.recordings.count == 5 && archive.corrections.count == 4)
        precondition(archive.progress.silentFrames == 132 && archive.progress.otherFrames == 25)
        precondition(archive.progress.confirmed == 2 && archive.progress.corrected == 3 && archive.progress.sessions == 2)
        precondition(archive.recordings.filter(\.pending).count == 2)
        precondition(archive.recordings.first { $0.id == "edited" }?.phrase == "Revised")
        precondition(archive.recordings.first { $0.id == "relabel" }?.phrase == "New label")
        precondition(archive.recordings.first { $0.matches("robin") }?.confirmed == true)
        precondition(archive.corrections.allSatisfy { !$0.matches("robin") && !$0.matches("pat") })
        let after = try Data(contentsOf: databaseURL)
        precondition(after == before)
    }

    private static func checkMilestones() {
        func next(_ frames: Int) -> Int? {
            let recording = LearningArchive.Recording(id: "test", phrase: "Hello", original: "Hello", confirmed: true,
                                                      pending: false, createdAt: nil, sessionID: nil, silent: true,
                                                      frames: frames)
            return LearningArchive.Progress(recordings: [recording], calibration: []).nextGoalMinutes
        }
        precondition(next(7499) == 5 && next(7500) == 15)
        precondition(next(22499) == 15 && next(22500) == nil)
    }

    private static func database(_ folder: URL, fill: ((String) -> Void) -> Void) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let file = folder.appendingPathComponent("corrections.sqlite3")
        precondition(sqlite3_open(file.path, &db) == SQLITE_OK)
        func execute(_ sql: String) { precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        execute("CREATE TABLE feedback (clip TEXT UNIQUE, source TEXT, phrase TEXT, frames BLOB)")
        fill(execute)
    }
}
