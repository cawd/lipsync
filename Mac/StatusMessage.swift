import Foundation

/// How a status looks, by what it means to the user.
enum StatusTone: Hashable {
    /// Ready to read. Color iPhone with a green check.
    case ready
    /// Still ready, with a word about the last reading. Color iPhone.
    case notice
    /// Working on it. Color iPhone and a spinner.
    case progress
    /// Blocked until the user does something. Red box, gray iPhone.
    case attention
    /// Resting with no iPhone. Neutral box, gray iPhone.
    case unavailable
}

/// What the status box says. The session's many reasons fold into a few
/// plain lines here. The reasons themselves stay as they are elsewhere.
struct StatusMessage: Hashable {
    var tone: StatusTone
    var symbol: String?
    var title: String
    var detail: String? = nil
    var spoken: String? = nil

    static let ready = StatusMessage(tone: .ready, title: "")
    static let invitation = StatusMessage(tone: .ready, title: "Try your first phrase",
                                          detail: "Hold, speak silently, then release")

    static let connecting = StatusMessage(tone: .progress, title: "Connecting")
    static let disconnected = StatusMessage(tone: .unavailable, title: "iPhone disconnected")
    static let connect = StatusMessage(tone: .notice, title: "Connect your iPhone")

    // MARK: Needs attention

    static let seeking = StatusMessage(tone: .attention, symbol: "viewfinder", title: "Face your iPhone")
    static let offline = StatusMessage(tone: .attention, title: "Couldn’t connect to your iPhone")
    static let network = StatusMessage(tone: .attention, title: "Allow Local Network access")
    static let readerFailed = StatusMessage(tone: .attention, title: "Lip reading couldn’t start")
    static let needsAccess = StatusMessage(tone: .attention, title: "Allow Accessibility to type in other apps")
    static func update(phone: Bool) -> StatusMessage {
        StatusMessage(tone: .attention, title: phone ? "Update LipSync on your iPhone" : "Update LipSync on your Mac")
    }

    /// Only reasons the user can act on keep their own wording.
    static func connection(_ reason: String, app: String) -> StatusMessage {
        switch reason {
        case "Allow LipSync in System Settings → Privacy & Security → Local Network.": network
        case "That iPhone has had too many pairing attempts. Try again later.":
            StatusMessage(tone: .attention, title: "Too many pairing attempts", detail: "Try again later")
        case _ where reason.hasPrefix("Too many pairing attempts. "):
            StatusMessage(tone: .attention, title: "Too many pairing attempts",
                          detail: plain(String(reason.dropFirst("Too many pairing attempts. ".count))))
        case _ where reason.hasPrefix("Allow camera access for "):
            StatusMessage(tone: .attention, title: "Camera access is off", detail: "Allow it for \(app) in iPhone Settings")
        default: offline
        }
    }

    // MARK: After a reading

    static let review = StatusMessage(tone: .notice, symbol: "questionmark.bubble",
                                      title: "Check the last phrase beside the pill")
    static let unread = StatusMessage(tone: .notice, symbol: "arrow.counterclockwise", title: "Couldn’t read that. Try again")
    static let tooShort = StatusMessage(tone: .notice, symbol: "arrow.counterclockwise", title: "Hold a little longer")
    static let unlearned = StatusMessage(tone: .notice, symbol: "info.circle", title: "Couldn’t learn from that correction")
    static let saved = StatusMessage(tone: .notice, symbol: "clock.arrow.circlepath",
                                     title: "Couldn’t type that. It’s saved in History")
    static let checkField = StatusMessage(tone: .notice, symbol: "text.cursor",
                                          title: "Check your text field. It may not match History")

    /// A reading that left no text. Nil when the user chose to discard it.
    static func reading(_ reason: String) -> StatusMessage? {
        switch reason {
        case "", "Phrase discarded.": nil
        case "Try a slightly longer phrase.": tooShort
        case "Couldn’t learn from that correction.": unlearned
        case "No words recognized.", "Couldn’t read that phrase. Try again.",
             "Tracking lost. Try again.", "Tracking changed. Face the camera and try again.", "Tracking was lost.",
             "Incomplete phrase. Please try again.", "Video skipped frames. Please try again.",
             "Video stopped. Please try again.", "The video was incomplete.", "Video skipped frames.",
             "Video stopped.", "The video from your iPhone was interrupted.", "The reader fell behind.",
             "The reader stopped working.", "Stopped after no words were recognized for a while.",
             "Reading stopped when this Mac locked or went to sleep.": unread
        default: StatusMessage(tone: .notice, symbol: "info.circle", title: plain(reason))
        }
    }

    /// A reading whose text is in History but may not be where it was meant to go.
    static func delivery(_ reason: String) -> StatusMessage {
        switch reason {
        case "Click where you want to type.", "Click a text field.",
             "The cursor moved. Text stayed in LipSync.",
             "This field doesn’t support direct typing.": saved
        case _ where reason.hasSuffix(" Your text is saved in History."): saved
        case "Couldn’t confirm typing. Check the editor before trying again.",
             "Couldn’t confirm the change. Check the text field.",
             "The previous phrase wasn’t fully updated. Check the text field and History.",
             "Couldn’t update the text field. Your correction is in History.",
             "Couldn’t remove the phrase from the text field. Delete it there.": checkField
        case "Allow Accessibility to type in other apps.": needsAccess
        default: StatusMessage(tone: .notice, symbol: "text.cursor", title: plain(reason))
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
