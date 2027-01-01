import Foundation

/// The consent disclosure, broken into lines of similar length.
enum BridgeDisclosure {
    static func lines(replaces: Bool) -> [String] {
        ["Share face motion and images", "while reading or previewing."]
            + (replaces ? ["Replaces your old Mac."] : [])
    }

    static func text(replaces: Bool) -> String { lines(replaces: replaces).joined(separator: "\n") }
    static func spoken(replaces: Bool) -> String { lines(replaces: replaces).joined(separator: " ") }
}
