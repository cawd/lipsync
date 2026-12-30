import Foundation
import CryptoKit
import SQLite3

/// No model, camera, settings, or user data. All corrections are synthetic.
@main
struct VisualMemoryChecks {
    static func main() async throws {
        checkLearning()
        try checkNativeCorrection()
        try await checkBackfill()
        print("Visual memory checks passed")
    }

    private static func checkNativeCorrection() throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LearningStore(root: root)
        func clip(_ value: UInt8) -> MouthClip {
            MouthClip(frames: Array(repeating: Data(repeating: value, count: MouthClip.frameSize), count: 24))
        }
        func signature(_ offset: Int) -> VisualSignature {
            var states = [Float](repeating: 0, count: 768 * 24)
            for i in 0..<24 { states[768 * i + i + offset] = 1 }
            return VisualSignature(states: states)!
        }
        let native = clip(40), stabilized = clip(41)
        let nativeSignature = signature(0), stabilizedSignature = signature(24)
        var memory = VisualMemory()
        let beams = ["first", "second"]
        _ = memory.capture(stabilized, signature: stabilizedSignature, beams: beams)
        try store.save(clip: native, original: "first", phrase: "first", confirmed: true)
        try store.save(clip: native, original: "first", phrase: "corrected")
        let jobs = try FileManager.default.contentsOfDirectory(at: store.pending, includingPropertiesForKeys: nil)
        precondition(jobs.count == 2)
        let expected = Data(native.frames.joined())
        let digest = SHA256.hash(data: expected).map { String(format: "%02x", $0) }.joined()
        for job in jobs {
            let bytes = try Data(contentsOf: job.appendingPathComponent("frames.gray"))
            let metadata = try Data(contentsOf: job.appendingPathComponent("metadata.json"))
            let values = try JSONDecoder().decode([String: String].self, from: metadata)
            precondition(bytes == expected && values["clip"] == digest)
        }
        memory.add(native, phrase: "corrected", backfill: false) { nativeSignature }
        memory.add(native, phrase: "older", backfill: true) { fatalError("Duplicate native backfill") }
        precondition(memory.capture(native, signature: nativeSignature, beams: beams)?.text == "corrected")
        precondition(memory.capture(stabilized, signature: stabilizedSignature, beams: beams) == nil,
                     "A stabilized signature was indexed under the native recording")
    }

    private static func checkLearning() {
        let clip = MouthClip(frames: Array(repeating: Data(repeating: 40, count: 7744), count: 24))
        var states = [Float](repeating: 0, count: 768 * 24)
        for i in 0..<24 { states[768 * i + i] = 1 }
        let signature = VisualSignature(states: states)!
        let beams = ["first", "second", "third"]
        var memory = VisualMemory()
        for _ in 0..<2 {
            precondition(memory.capture(clip, signature: signature, beams: beams) == nil)
        }
        memory.add(clip, phrase: "corrected", backfill: false) { fatalError("Re-encoded cached hold") }
        let result = memory.capture(clip, signature: signature, beams: beams)
        precondition(result?.text == "corrected" && result?.original == "first")
        precondition(result?.alternatives == ["first", "second"])
        precondition(memory.strongMatch)
        precondition(memory.capture(clip, signature: nil, beams: beams) == nil && !memory.strongMatch)
        _ = memory.capture(clip, signature: signature, beams: beams)
        memory.add(clip, phrase: "revised", backfill: false) { fatalError("Re-encoded during edit") }
        memory.add(clip, phrase: "older", backfill: true) { fatalError("Backfill overwrote edit") }
        precondition(memory.capture(clip, signature: signature, beams: beams)?.text == "revised")

        // An edit to a previous clip must never use the last hold's features.
        let other = MouthClip(frames: Array(repeating: Data(repeating: 41, count: 7744), count: 24))
        var encoded = false
        memory.add(other, phrase: "other", backfill: false) { encoded = true; return nil }
        precondition(encoded)
    }

    private static func checkBackfill() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("parker")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = folder.appendingPathComponent("corrections.sqlite3")
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        func execute(_ query: String) {
            precondition(sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK)
        }
        execute("CREATE TABLE feedback (phrase TEXT, frames BLOB)")
        execute("BEGIN")
        for i in 0..<100 { execute("INSERT INTO feedback VALUES ('p\(i)',zeroblob(5*7744))") }
        execute("INSERT INTO feedback VALUES ('text',NULL),('bad',zeroblob(7))")
        execute("COMMIT")
        let before = try Data(contentsOf: url)
        var labels = [String]()
        await VisualMemory.backfill(store: LearningStore(root: root)) { clip, phrase, parent in
            precondition(parent == nil)
            precondition(clip.frames.count == 5)
            labels.append(phrase)
        }
        precondition(labels == (4...99).reversed().map { "p\($0)" })
        let after = try Data(contentsOf: url)
        precondition(before == after)

        let phrase = "My name is Rowan Miles"
        execute("INSERT INTO feedback VALUES ('My name is Rowan Miles', zeroblob(30*7744))")
        let bytes = Data(count: 30 * 7744)
        let key = SHA256.hash(data: bytes + Data(phrase.utf8)).map { String(format: "%02x", $0) }.joined()
        let spans = folder.appendingPathComponent("name-spans.json")
        try JSONEncoder().encode([key: [11, 28]]).write(to: spans)
        var segments = 0
        await VisualMemory.backfill(store: LearningStore(root: root)) { clip, label, parent in
            guard let parent else { return }
            precondition(parent == Data(SHA256.hash(data: bytes)))
            precondition(label == "Rowan Miles" && clip.frames.count == 17)
            segments += 1
        }
        precondition(segments == 1)
        execute("UPDATE feedback SET phrase='My name is Robin West' WHERE phrase='My name is Rowan Miles'")
        execute("ALTER TABLE feedback ADD COLUMN kind TEXT NOT NULL DEFAULT 'corrected'")
        execute("INSERT INTO feedback VALUES ('Confirmed only', zeroblob(30*7744), 'confirmed')")
        sqlite3_close(db)
        await VisualMemory.backfill(store: LearningStore(root: root)) { _, text, parent in
            precondition(text != "Confirmed only", "A confirmation entered visual replacement memory")
            precondition(parent == nil, "A name alignment survived a relabel")
        }
    }
}
