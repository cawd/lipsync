import Foundation
import Observation

struct PhraseRule: Codable, Identifiable, Equatable {
    var id = UUID()
    var phrase: String
    var expansion: String

    static let examples = [
        PhraseRule(phrase: "confirm", expansion: "Sounds good!"),
        PhraseRule(phrase: "running late", expansion: "I’m running a few minutes late. I’ll be there soon."),
        PhraseRule(phrase: "quick recap", expansion: "Could you send me a short recap of the meeting? Please include the decisions we made, who’s taking the lead on each next step, and anything we still need to work out before Friday."),
        PhraseRule(phrase: "call back", expansion: "Can I call you back in ten minutes?"),
        PhraseRule(phrase: "minimize lines", expansion: "prioritize organizational minimalism, without comments, and make the diff short with every line being important.")
    ]

    static func normalized(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .lowercased()
            .split { $0.isWhitespace || $0.isPunctuation }
            .joined(separator: " ")
    }
}

@MainActor @Observable
final class LipPreferences {
    @ObservationIgnored private let defaults: UserDefaults
    var rules: [PhraseRule] { didSet { save(rules, key: "phraseRules") } }
    var shortcut: HoldShortcut { didSet { save(shortcut, key: "holdShortcut") } }
    var shortcutEnabled: Bool { didSet { defaults.set(shortcutEnabled, forKey: "shortcutEnabled") } }
    var selfImprovement: Bool { didSet { defaults.set(selfImprovement, forKey: "selfImprovement") } }
    var recordingShortcut = false
    var shortcutError: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func read<T: Decodable>(_ key: String, fallback: T) -> T {
            guard let data = defaults.data(forKey: key),
                  let value = try? JSONDecoder().decode(T.self, from: data) else { return fallback }
            return value
        }
        rules = read("phraseRules", fallback: PhraseRule.examples)
        shortcut = read("holdShortcut", fallback: HoldShortcut.defaultValue)
        shortcutEnabled = defaults.object(forKey: "shortcutEnabled") as? Bool ?? true
        selfImprovement = defaults.bool(forKey: "selfImprovement")
    }

    func expand(_ text: String) -> String {
        let key = PhraseRule.normalized(text)
        guard !key.isEmpty, let match = rules.first(where: { PhraseRule.normalized($0.phrase) == key }),
              !match.expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        return match.expansion
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}
