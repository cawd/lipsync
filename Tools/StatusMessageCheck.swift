import Foundation

@main struct StatusMessageCheck {
    typealias M = StatusMessage
    static func main() throws {
        let readings = ["No words recognized.", "Couldn’t read that phrase. Try again.", "Try a slightly longer phrase.",
                        "Phrase discarded.", "Tracking lost. Try again.", "Tracking changed. Face the camera and try again.",
                        "Incomplete phrase. Please try again.", "Video skipped frames. Please try again.",
                        "Video stopped. Please try again.", "The video from your iPhone was interrupted.",
                        "The reader fell behind.", "Stopped after no words were recognized for a while.",
                        "Reading stopped when this Mac locked or went to sleep.", "Couldn’t learn from that correction."]
        let shown = Set(readings.map(M.reading))
        precondition(shown.count == 6 && !shown.contains { $0.symbol == "info.circle" && $0 != M.unlearned })

        let deliveries = ["Click where you want to type.", "Click a text field.", "The cursor moved. Text stayed in LipSync.",
                          "This field doesn’t support direct typing.",
                          "Couldn’t confirm typing. Check the editor before trying again.",
                          "Couldn’t confirm the change. Check the text field.",
                          "The previous phrase wasn’t fully updated. Check the text field and History.",
                          "Couldn’t update the text field. Your correction is in History.",
                          "Couldn’t remove the phrase from the text field. Delete it there.",
                          "Allow Accessibility to type in other apps."]
        precondition(Set(deliveries.map(M.delivery)) == [M.saved, M.moved, M.unsupported, M.checkField, M.notUpdated, M.notRemoved, M.needsAccess])
        precondition(M.delivery("The cursor moved. Text stayed in LipSync.") == M.moved)
        precondition(M.delivery("This field doesn’t support direct typing.") == M.unsupported)
        precondition(M.delivery("The connection ended. Your text is saved in History.") == M.stoppedEarly)

        func c(_ s: String) -> M { M.connection(s, app: "LipSync") }
        precondition(c("Pairing timed out. Try again.") == M.offline)
        precondition(M.connection("Any engine error", app: "LipSync", readerFailed: true) == M.readerFailed)
        precondition(c("Too many pairing attempts. Try again in 2 minutes.").detail == "Try again in 2 minutes")
        precondition(c("Allow camera access for LipSync in Settings on your iPhone, then try again.").title == "Camera access is off")
        // Unknown reasons are still shown.
        precondition(M.reading("Something new.").title == "Something new")
        precondition(M.delivery("Something new.").title == "Something new")

        // The reasons matched here must still be the ones the app produces.
        let sources = try ["Mac/ReadingSession.swift", "Mac/CursorInsertion.swift", "Mac/SelfImprovement.swift",
                           "Mac/DesktopController.swift", "Mac/NearbyReceiver.swift", "Shared/NearbyPairing.swift"]
            .map { try String(contentsOfFile: $0, encoding: .utf8) }.joined()
        let table = try String(contentsOfFile: "Mac/StatusMessage.swift", encoding: .utf8)
        var matched = readings + deliveries
        for line in table.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("case \"") || text.hasPrefix("\"") else { continue }
            matched += text.split(separator: "\"", omittingEmptySubsequences: false).enumerated()
                .filter { $0.offset % 2 == 1 }.map { String($0.element) }
        }
        matched += [" Your text is saved in History.", "Too many pairing attempts. ", "Allow camera access for "]
        for reason in matched { precondition(sources.contains(reason), "No longer produced: \(reason)") }
        precondition(StatusWait.none.stage(after: 0) == .long)
        precondition(StatusWait.away.stage(after: 1) == .brief && StatusWait.away.stage(after: 4) == .settled
                     && StatusWait.away.stage(after: 20) == .long)
        precondition(StatusWait.joining.stage(after: 0.5) == .brief && StatusWait.joining.stage(after: 1) == .settled)
        print("Status message checks passed")
    }
}
