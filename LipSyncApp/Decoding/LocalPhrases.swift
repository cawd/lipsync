import Foundation

/// Only explicit corrections enter this private, device-local phrase dictionary.
/// No video, keyboard context or audio is written here.
actor LocalPhrases {
    private let url: URL
    init(url: URL = URL.applicationSupportDirectory.appendingPathComponent("LipSync/phrases.json")) {
        self.url = url
    }

    private func key(_ string: String) -> String {
        string.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private func read() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    }

    func save(original: String, phrase: String) throws {
        try Task.checkCancellation()
        let source = key(original)
        let value = phrase.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !source.isEmpty, !key(value).isEmpty, value.count <= 240 else {
            throw DecodeError.server("Enter a phrase of up to 240 characters.")
        }
        var entries = try read()
        entries[source] = value
        var directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        try JSONEncoder().encode(entries).write(to: url, options: [.atomic, .completeFileProtection])
    }

    func apply(to result: DecodeResult, recognizeNames: Bool = false,
               visual: [(name: String, score: Float)] = []) -> DecodeResult {
        let entries = (try? read()) ?? [:]
        let exact = entries[key(result.text)]
        let selected = exact ?? (recognizeNames ? PersonalNames.resolve(result.text, corrections: entries, visual: visual) : nil)
        guard let selected else { return result }
        let choice = recognizeNames ? PersonalNames.formatted(selected) : selected
        let remaining = ([result.text] + result.alternatives).filter { key($0) != key(choice) }
        return DecodeResult(text: choice, alternatives: Array(remaining.prefix(2)),
                            mock: false, original: result.text)
    }
}
