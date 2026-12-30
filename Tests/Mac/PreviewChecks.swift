import Foundation

@main
struct PreviewChecks {
    static func main() {
        // This standalone probe has its own defaults domain. Never change
        // the installed app's choice, even temporarily, to exercise the lock.
        precondition(Bundle.main.bundleIdentifier == nil)
        let initial = MacReaderChoice.selected
        let next: MacReaderChoice = initial == .personal ? .quick : .personal
        MacReaderChoice.selected = next
        precondition(MacReaderChoice.selected == (CommandLine.arguments.contains("--preview") ? initial : next))
        if !MacReaderChoice.preview {
            UserDefaults.standard.removeObject(forKey: "macReaderChoice")
        }
        print("Reader persistence passed, preview =", MacReaderChoice.preview)
    }
}
