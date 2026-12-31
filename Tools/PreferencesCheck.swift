import Foundation

@main struct PreferencesCheck {
    @MainActor static func main() {
        let suite = "LipSync.test." + UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let settings = LipPreferences(defaults: store)
        precondition(store.data(forKey: "phraseRules") == nil)
        precondition(settings.rules == PhraseRule.examples)
        let triggers = settings.rules.map { PhraseRule.normalized($0.phrase) }
        precondition(!triggers.contains("") && Set(triggers).count == settings.rules.count)
        precondition(settings.expand("Confirm!") == "Sounds good!")
        precondition(settings.expand("Quick recap").hasSuffix("before Friday."))
        precondition(settings.expand("  MINIMIZE   lines! ") == "prioritize organizational minimalism, without comments, and make the diff short with every line being important.")
        precondition(settings.expand("please minimize lines") == "please minimize lines")
        precondition(settings.expand("minimize") == "minimize")
        settings.rules.removeAll { $0.phrase == "confirm" }
        let edited = LipPreferences(defaults: store)
        precondition(edited.rules == settings.rules && edited.expand("Confirm!") == "Confirm!")
        settings.rules = [PhraseRule(phrase: "A", expansion: "B"), PhraseRule(phrase: "B", expansion: "C")]
        settings.shortcutEnabled = false
        settings.shortcut = .defaultValue
        let next = LipPreferences(defaults: store)
        precondition(next.expand("a") == "B" && next.rules == settings.rules)
        precondition(next.shortcut == .defaultValue && !next.shortcutEnabled)
        precondition(!settings.selfImprovement && !next.selfImprovement)
        settings.selfImprovement = true
        precondition(LipPreferences(defaults: store).selfImprovement)
        settings.selfImprovement = false
        precondition(!LipPreferences(defaults: store).selfImprovement)
        next.rules = []
        precondition(LipPreferences(defaults: store).rules.isEmpty)
        print("Shortcut examples, exact phrase, no chaining, persistence and deletion passed")
    }
}
