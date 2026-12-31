import Foundation

extension Notification.Name {
    static let vocabularyChanged = Self("LipSyncVocabularyChanged")
}

struct VocabularyEntry: Identifiable, Codable, Equatable, Sendable {
    let text: String
    let source: String
    var id: String { text.lowercased() }
}

/// Explicit additions and muted hints live separately from exact phrase edits.
/// An edit remains effective even if the user removes its broader spelling hint.
struct PersonalVocabulary: Sendable {
    static let limit = 24
    private struct Settings: Codable {
        var added = [VocabularyEntry]()
        var muted = Set<String>()
    }
    let folder: URL
    init(folder: URL = URL.applicationSupportDirectory.appendingPathComponent("LipSync")) {
        self.folder = folder
    }
    private var url: URL { folder.appendingPathComponent("vocabulary.json") }

    static func clean(_ text: String) -> String? {
        guard text.utf8.count <= 256, !text.contains(where: \.isNewline) else { return nil }
        let terms = text.replacingOccurrences(of: "’", with: "'").split(whereSeparator: \.isWhitespace)
        guard (1...6).contains(terms.count) else { return nil }
        let value = terms.joined(separator: " ")
        guard value.count <= 64, terms.allSatisfy({
            $0.first?.isLetter == true && $0.last?.isLetter == true &&
            $0.allSatisfy { $0.isASCII && ($0.isLetter || $0 == "'" || $0 == "-") }
        }) else { return nil }
        return value
    }

    private func read() throws -> Settings {
        guard FileManager.default.fileExists(atPath: url.path) else { return Settings() }
        return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: url))
    }

    private func write(_ settings: Settings) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(settings).write(to: url, options: [.atomic, .completeFileProtection])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func add(_ texts: [String], source: String) throws {
        var settings = try read()
        for text in texts {
            guard let value = Self.clean(text) else {
                throw DecodeError.server("Use up to six English words and 64 characters.")
            }
            let item = VocabularyEntry(text: value, source: source)
            settings.muted.remove(item.id)
            settings.added.removeAll { $0.id == item.id }
            settings.added.insert(item, at: 0)
        }
        guard settings.added.count <= Self.limit else {
            throw DecodeError.server("Keep up to 24 personal entries. Remove an entry to make room.")
        }
        try write(settings)
    }

    func remove(_ entry: VocabularyEntry) throws {
        var settings = try read()
        settings.added.removeAll { $0.id == entry.id }
        settings.muted.insert(entry.id)
        try write(settings)
    }

    func entries() throws -> [VocabularyEntry] {
        let settings = try read()
        let correctionsURL = folder.appendingPathComponent("phrases.json")
        let corrections = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: correctionsURL))) ?? [:]
        var seen = settings.muted.union(settings.added.map(\.id))
        let hints = Self.learned(from: corrections).filter { seen.insert($0.lowercased()).inserted }
        return settings.added + hints.prefix(12).map { VocabularyEntry(text: $0, source: "Correction") }
    }

    /// A manual spelling may also have been confirmed in a past correction.
    /// Preserve the displayed source while carrying that evidence into search.
    func decoderEntries(approved: [String] = []) throws -> [VocabularyEntry] {
        let items = try entries()
        let stored = approved.map { VocabularyEntry(text: $0, source: "Keyboard") }
        let used = Set(stored.map(\.id))
        let all = stored + items.filter { !used.contains($0.id) }
        guard !all.isEmpty, all.contains(where: { $0.source != "Correction" }) else { return all }
        let phrases = folder.appendingPathComponent("phrases.json")
        let edits = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: phrases))) ?? [:]
        let supported = Set(Self.learned(from: edits).map { $0.lowercased() })
        return all.map { supported.contains($0.id) ? VocabularyEntry(text: $0.text, source: "Correction") : $0 }
    }

    static func learned(from edits: [String: String]) -> [String] {
        // Prefer an entire corrected name over a single ambiguous given name.
        var counts = [String: Int]()
        var displays = [String: String]()
        for (source, target) in edits.sorted(by: { $0.key < $1.key }) {
            let value: String
            let name = PersonalNames.name(in: target)
            if let name {
                value = name
            } else {
                let before = source.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                let after = target.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                let lower = after.map { $0.lowercased() }
                var start = 0, end = 0
                while start < min(before.count, after.count), before[start] == lower[start] { start += 1 }
                while end < min(before.count, after.count) - start,
                      before[before.count-end-1] == lower[after.count-end-1] { end += 1 }
                let changed = after.dropFirst(start).dropLast(end)
                guard !changed.isEmpty, changed.count <= 3 else { continue }
                value = changed.joined(separator: " ")
                guard value.count >= 4 else { continue }
            }
            guard let hint = clean(value) else { continue }
            let key = hint.lowercased()
            counts[key, default: 0] += name == nil ? 1 : 10
            displays[key] = hint
        }
        return counts.keys.sorted {
            counts[$0] == counts[$1] ? $0 < $1 : counts[$0]! > counts[$1]!
        }.compactMap { displays[$0] }
    }
}
