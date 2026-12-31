import CryptoKit
import Foundation
import SQLite3

/// Owned by CoreMLDecoder. Nothing here is written to disk. Only explicit
/// corrections enter the index. A hold's signature is transient until Save.
struct VisualMemory {
    private static let limit = 96
    private struct Entry {
        let id: Data
        let phrase: String
        let signature: VisualSignature
    }

    private var entries: [Entry] = []
    // Track derived examples by the full recording that authorized them.
    private var segments: [Data: Entry] = [:]

    mutating func clearSegments() { segments.removeAll() }

    private var last: (id: Data, signature: VisualSignature)?
    private(set) var strongMatch = false
    private(set) var manualSuggestion: String?

    private static func identity(_ clip: MouthClip) -> Data {
        var hash = SHA256()
        for frame in clip.frames { hash.update(data: frame) }
        return Data(hash.finalize())
    }

    mutating func capture(_ clip: MouthClip, signature: VisualSignature?, beams: [String],
                          evidence: VisualPhraseMatcher.Evidence? = nil) -> DecodeResult? {
        last = nil
        manualSuggestion = nil
        strongMatch = false
        guard let signature, let original = beams.first else { return nil }
        last = (Self.identity(clip), signature)
        let examples = (entries + segments.values).map { (signature: $0.signature, phrase: $0.phrase) }
        let ranked = VisualPhraseMatcher.ranked(signature, examples: examples)
        var matched = VisualPhraseMatcher.match(ranked, frames: clip.frames.count, candidates: beams)
            ?? VisualPhraseMatcher.repeatedName(signature, examples: examples)
        if matched == nil, let evidence {
            // Never promote name spans as whole corrections. A derived span
            // may compete with the winner, but cannot bolster the margin.
            let full = segments.isEmpty ? ranked : VisualPhraseMatcher.ranked(signature,
                examples: entries.map { ($0.signature, $0.phrase) })
            if full.first?.phrase == ranked.first?.phrase,
               let recovered = VisualPhraseMatcher.recover(full, frames: clip.frames.count,
                                                           top: original, alternatives: Array(beams.dropFirst()),
                                                           evidence: evidence),
               !PersonalNames.conflictingIntroduction(recovered.phrase, candidates: beams) {
                if recovered.automatic { matched = recovered.phrase }
                else { manualSuggestion = recovered.phrase }
            }
        }
        guard let phrase = matched else { return nil }
        // The repeated-name fallback can also produce a replacement.
        guard VisualPhraseMatcher.markers(original) == VisualPhraseMatcher.markers(phrase),
              !PersonalNames.conflictingIntroduction(phrase, candidates: beams) else { return nil }
        // Only full, explicitly corrected phrases qualify. A derived name span
        // or a weaker match must never displace a known text correction.
        strongMatch = entries.contains {
            $0.phrase == phrase && VisualPhraseMatcher.similarity(signature, $0.signature) >= 0.88
        }
        return DecodeResult(text: phrase, alternatives: Array(beams.filter { $0 != phrase }.prefix(2)),
                            mock: false, original: original)
    }

    /// Full, explicitly saved phrases only. Never treat a derived span as a sentence.
    func suggestion(for signature: VisualSignature?, beams: [String]) -> String? {
        guard let signature, !entries.isEmpty else { return nil }
        return VisualPhraseMatcher.suggestion(signature,
            examples: entries.map { ($0.signature, $0.phrase) }, candidates: beams)
    }

    func names(for signature: VisualSignature?, text: String) -> [(name: String, score: Float)] {
        guard let signature, PersonalNames.name(in: text) != nil else { return [] }
        return entries.compactMap { example in
            guard let name = PersonalNames.name(in: example.phrase) else { return nil }
            return (name, VisualPhraseMatcher.similarity(signature, example.signature))
        }
    }

    /// New corrections override an older label for the same bytes. Backfill
    /// arrives newest first and must never undo an edit made while it runs.
    mutating func add(_ clip: MouthClip, phrase: String, backfill: Bool, parent: Data? = nil,
                      encode: () -> VisualSignature?) {
        let id = Self.identity(clip)
        if let parent {
            guard let source = entries.first(where: { $0.id == parent }),
                  PersonalNames.name(in: source.phrase) == phrase,
                  !segments.values.contains(where: { $0.id == id }),
                  !entries.contains(where: { $0.id == id }),
                  let signature = encode() else { return }
            segments[parent] = Entry(id: id, phrase: phrase, signature: signature)
            return
        }
        let previous = entries.firstIndex { $0.id == id }
        if backfill && (entries.count >= Self.limit || previous != nil) { return }
        let cached = last?.id == id ? last?.signature : previous.map { entries[$0].signature }
        guard let signature = cached ?? encode() else { return }
        let entry = Entry(id: id, phrase: PersonalNames.formatted(phrase), signature: signature)
        if backfill {
            entries.append(entry)
        } else {
            segments.removeValue(forKey: id)
            if let previous { entries.remove(at: previous) }
            entries.insert(entry, at: 0)
            if entries.count > Self.limit { segments.removeValue(forKey: entries.removeLast().id) }
        }
    }

    /// Snapshot only row IDs. Read each clip separately so no SQLite read lock
    /// or archive of video is held while waiting on the camera or MLX.
    static func backfill(store: LearningStore,
                         consume: (MouthClip, String, Data?) async -> Void) async {
        let local = store.root.appendingPathComponent("parker/corrections.sqlite3")
        let database: URL
        if FileManager.default.fileExists(atPath: local.path) {
            database = local
        } else if let worker = Bundle.main.object(forInfoDictionaryKey: "LipSyncTrainer") as? String {
            database = URL(fileURLWithPath: worker).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("server/data/parker/corrections.sqlite3")
        } else { return }

        let spansURL = local.deletingLastPathComponent().appendingPathComponent("name-spans.json")
        let spans = try? JSONDecoder().decode([String: [Int]].self, from: Data(contentsOf: spansURL))
        let hasKind = query(database, "SELECT 1 FROM pragma_table_info('feedback') WHERE name='kind'") {
            sqlite3_step($0) == SQLITE_ROW
        } ?? false
        let corrected = hasKind ? "AND kind = 'corrected'" : ""
        let ids: [Int64] = query(database, """
            SELECT rowid FROM feedback WHERE typeof(frames) = 'blob' \(corrected)
            AND length(frames) BETWEEN 5 * 7744 AND 375 * 7744 AND length(frames) % 7744 = 0
            AND length(phrase) BETWEEN 1 AND 240 ORDER BY rowid DESC LIMIT \(limit)
            """) { statement in
                var rows = [Int64]()
                while sqlite3_step(statement) == SQLITE_ROW {
                    rows.append(sqlite3_column_int64(statement, 0))
                }
                return rows
            } ?? []
        for id in ids {
            guard !Task.isCancelled else { return }
            if let (clip, phrase) = read(database, id: id, corrected: corrected) {
                await consume(clip, phrase, nil)
                // Use only boundaries aligned to this exact recording and label.
                // The name-only example has its own visual signature.
                if let spans, let name = PersonalNames.name(in: phrase) {
                    var hash = SHA256()
                    for frame in clip.frames { hash.update(data: frame) }
                    hash.update(data: Data(phrase.utf8))
                    let key = hash.finalize().map { String(format: "%02x", $0) }.joined()
                    if let range = spans[key], range.count == 2,
                       range[0] >= 0, range[1] <= clip.frames.count, range[1] >= 5,
                       range[0] <= range[1] - 5 {
                        await consume(MouthClip(frames: Array(clip.frames[range[0]..<range[1]])), name, Self.identity(clip))
                    }
                }
            }
        }
    }

    private static func read(_ database: URL, id: Int64, corrected: String) -> (MouthClip, String)? {
        query(database, "SELECT phrase, frames FROM feedback WHERE rowid = ? \(corrected)") { statement in
            sqlite3_bind_int64(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_ROW,
                  let label = sqlite3_column_text(statement, 0) else { return nil }
            let phrase = String(cString: label)
            let count = Int(sqlite3_column_bytes(statement, 1)), size = MouthClip.frameSize
            guard phrase.count <= 240, phrase.contains(where: { $0.isLetter || $0.isNumber }),
                  count.isMultiple(of: size), (5...375).contains(count / size),
                  let bytes = sqlite3_column_blob(statement, 1) else { return nil }
            let frames = stride(from: 0, to: count, by: size).map {
                Data(bytes: bytes.advanced(by: $0), count: size)
            }
            return (MouthClip(frames: frames), phrase)
        }
    }

    private static func query<T>(_ database: URL, _ sql: String,
                                 body: (OpaquePointer) -> T?) -> T? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 250)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        return body(statement)
    }
}
