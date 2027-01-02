import Foundation

/// What the status box says. The session's many reasons fold into a few
/// plain lines here. The reasons themselves stay as they are elsewhere.
struct StatusMessage: Hashable {
    var symbol: String?
    var title: String
    var detail: String? = nil
    var spoken: String? = nil

    static let seeking = StatusMessage(symbol: "viewfinder", title: "Face your iPhone")
    static let invitation = StatusMessage(title: "Try your first phrase", detail: "Hold, speak silently, then release")
    static let review = StatusMessage(symbol: "questionmark.bubble", title: "Check the last phrase beside the pill")
    static let pairing = StatusMessage(title: "Pairing with iPhone")
    static let connecting = StatusMessage(title: "Connecting")
    static let looking = StatusMessage(title: "Looking for your iPhone")
    static let connect = StatusMessage(title: "Connect your iPhone")
    static let paused = StatusMessage(title: "iPhone disconnected")
    static func waiting(_ app: String) -> StatusMessage {
        StatusMessage(title: "Open \(app) on your iPhone")
    }
    static func update(phone: Bool) -> StatusMessage {
        StatusMessage(title: phone ? "Update LipSync on your iPhone" : "Update LipSync on your Mac")
    }

    // MARK: After a reading

    static let unread = retry("No words recognized. Try again")
    static let tooShort = retry("Hold a little longer")
    static let discarded = StatusMessage(symbol: "xmark.circle", title: "Phrase discarded")
    static let lostFace = retry("Lost sight of your face. Try again", symbol: "viewfinder")
    static let interrupted = retry("Reading was interrupted. Try again")
    static let unlearned = StatusMessage(symbol: "info.circle", title: "Couldn’t learn from that correction")

    static let saved = StatusMessage(symbol: "text.cursor", title: "Saved in History",
                                     detail: "Click a text field before reading to type there")
    static let moved = StatusMessage(symbol: "text.cursor", title: saved.title,
                                     detail: "The cursor or text field changed")
    static let unsupported = StatusMessage(symbol: "text.cursor", title: saved.title,
                                           detail: "Couldn’t type in that field")
    static let stoppedEarly = StatusMessage(symbol: "clock.arrow.circlepath", title: "Reading stopped early",
                                            detail: "Your text is saved in History")
    static let checkField = StatusMessage(symbol: "text.cursor", title: "Check your text field",
                                          detail: "Make sure the text looks right")
    static let notUpdated = StatusMessage(symbol: "text.cursor", title: "Couldn’t update your text field",
                                          detail: "Your correction is in History")
    static let notRemoved = StatusMessage(symbol: "text.cursor", title: "Couldn’t remove that phrase",
                                          detail: "Delete it from your text field")
    static let needsAccess = StatusMessage(symbol: "text.cursor", title: "Allow Accessibility to type in other apps")

    private static func retry(_ title: String, symbol: String = "arrow.counterclockwise") -> StatusMessage {
        StatusMessage(symbol: symbol, title: title)
    }

    /// A reading that left no text.
    static func reading(_ reason: String) -> StatusMessage {
        switch reason {
        case "No words recognized.", "Couldn’t read that phrase. Try again.": unread
        case "Try a slightly longer phrase.": tooShort
        case "Phrase discarded.": discarded
        case "Tracking lost. Try again.", "Tracking changed. Face the camera and try again.",
             "Tracking was lost.": lostFace
        case "Couldn’t learn from that correction.": unlearned
        case "Incomplete phrase. Please try again.", "Video skipped frames. Please try again.",
             "Video stopped. Please try again.", "The video was incomplete.", "Video skipped frames.",
             "Video stopped.", "The video from your iPhone was interrupted.", "The reader fell behind.",
             "The reader stopped working.", "Stopped after no words were recognized for a while.",
             "Reading stopped when this Mac locked or went to sleep.": interrupted
        default: StatusMessage(symbol: "info.circle", title: plain(reason))
        }
    }

    /// A reading whose text is in History but may not be where it was meant to go.
    static func delivery(_ reason: String) -> StatusMessage {
        switch reason {
        case "Click where you want to type.", "Click a text field.": saved
        case "The cursor moved. Text stayed in LipSync.": moved
        case "This field doesn’t support direct typing.": unsupported
        case "Couldn’t confirm typing. Check the editor before trying again.",
             "Couldn’t confirm the change. Check the text field.",
             "The previous phrase wasn’t fully updated. Check the text field and History.": checkField
        case "Couldn’t update the text field. Your correction is in History.": notUpdated
        case "Couldn’t remove the phrase from the text field. Delete it there.": notRemoved
        case "Allow Accessibility to type in other apps.": needsAccess
        case _ where reason.hasSuffix(" Your text is saved in History."): stoppedEarly
        default: StatusMessage(symbol: "text.cursor", title: plain(reason))
        }
    }

    // MARK: Connection

    static let network = StatusMessage(title: "Allow Local Network access")
    static let offline = StatusMessage(title: "Couldn’t connect to your iPhone")
    static let readerFailed = StatusMessage(title: "Lip reading couldn’t start")

    /// Only reasons the user can act on keep their own wording.
    static func connection(_ reason: String, app: String, readerFailed failed: Bool = false) -> StatusMessage {
        if failed { return readerFailed }
        return switch reason {
        case "Allow LipSync in System Settings → Privacy & Security → Local Network.": network
        case "Can’t search for iPhone. Check Wi-Fi on this Mac.":
            StatusMessage(title: offline.title, detail: "Check Wi-Fi on this Mac")
        case "That iPhone has had too many pairing attempts. Try again later.":
            StatusMessage(title: "Too many pairing attempts", detail: "Try again later")
        case _ where reason.hasPrefix("Too many pairing attempts. "):
            StatusMessage(title: "Too many pairing attempts",
                          detail: plain(String(reason.dropFirst("Too many pairing attempts. ".count))))
        case _ where reason.hasPrefix("Allow camera access for "):
            StatusMessage(title: "Camera access is off", detail: "Allow it for \(app) in iPhone Settings")
        default: offline
        }
    }

    static func plain(_ text: String) -> String {
        text.hasSuffix(".") && !text.hasSuffix("..") ? String(text.dropLast()) : text
    }
}

/// Keeps brief connection states out of the status box.
enum StatusWait: Equatable {
    case none
    /// No saved iPhone in sight, at launch or after a drop.
    case away
    /// The saved iPhone is reconnecting or the reader is loading.
    case joining
    /// Just connected, before the camera has had time to find a face.
    case arriving

    enum Stage: Int, Comparable {
        case brief, settled, long
        static func < (a: Stage, b: Stage) -> Bool { a.rawValue < b.rawValue }
    }

    /// Seconds after which each later stage begins.
    var delays: [Double] {
        switch self {
        case .none: []
        case .away: [4, 20]
        case .joining: [1]
        case .arriving: [1.5]
        }
    }

    func stage(after seconds: Double) -> Stage {
        guard self != .none else { return .long }
        return Stage(rawValue: delays.filter { seconds >= $0 }.count) ?? .long
    }
}
