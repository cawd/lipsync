import Foundation

/// Holds messages from the Mac until the interface listens for them.
struct ChannelInbox<Message> {
    static var limit: Int { 64 }
    /// Bounds memory when every waiting message is near the size limit.
    static var byteLimit: Int { 2 * 1024 * 1024 }

    private var waiting = [(message: Message, bytes: Int)]()
    private var bytes = 0
    var listening = false

    var count: Int { waiting.count }

    /// Returns the message when it should be delivered now.
    mutating func receive(_ message: Message, bytes size: Int) -> Message? {
        if listening { return message }
        waiting.append((message, size))
        bytes += size
        while waiting.count > Self.limit || (bytes > Self.byteLimit && waiting.count > 1) {
            bytes -= waiting.removeFirst().bytes
        }
        return nil
    }

    mutating func drain() -> [Message] {
        defer { clear() }
        return waiting.map(\.message)
    }

    mutating func clear() {
        waiting = []
        bytes = 0
    }
}

/// Features the interface declares for the next negotiation.
struct ChannelFeatures {
    static let key = "LipSync.jsFeatures.v1"
    static let limit = 32
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// `^js\.[a-z0-9.-]{1,40}$`
    static func isValid(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (4...43).contains(bytes.count), bytes.starts(with: "js.".utf8) else { return false }
        return bytes.dropFirst(3).allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 46 || $0 == 45
        }
    }

    private static func distinct(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    /// Stored values may come from a newer interface, so invalid ones are skipped.
    func load() -> [String] {
        Array(Self.distinct((defaults.stringArray(forKey: Self.key) ?? []).filter(Self.isValid)).prefix(Self.limit))
    }

    /// Stores all of `names` or, when any is invalid, none.
    func save(_ names: [String]) -> [String]? {
        let unique = Self.distinct(names)
        guard names.count <= Self.limit, unique.allSatisfy(Self.isValid) else { return nil }
        if unique.isEmpty { defaults.removeObject(forKey: Self.key) }
        else { defaults.set(unique, forKey: Self.key) }
        return unique
    }
}

enum ChannelRaw {
    static let tags = 201...255
    static let maxBytes = 8 * 1024

    static func decode(tag: Double, base64: String) -> (tag: UInt8, body: Data)? {
        guard let whole = Int(exactly: tag), tags.contains(whole),
              base64.utf8.count <= (maxBytes + 2) / 3 * 4,
              let body = Data(base64Encoded: base64), body.count <= maxBytes else { return nil }
        return (UInt8(whole), body)
    }
}
