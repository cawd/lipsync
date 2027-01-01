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

    static func plausible(tag: Double, base64: String) -> Bool {
        guard let whole = Int(exactly: tag), tags.contains(whole) else { return false }
        return base64.utf8.count <= (maxBytes + 2) / 3 * 4
    }

    static func decode(tag: Double, base64: String) -> (tag: UInt8, body: Data)? {
        guard plausible(tag: tag, base64: base64), let whole = Int(exactly: tag),
              let body = Data(base64Encoded: base64), body.count <= maxBytes else { return nil }
        return (UInt8(whole), body)
    }
}

/// Bounds sends that wait to be encoded.
struct ChannelSendGate {
    static let maxCalls = 128
    static let maxBytes = 1024 * 1024
    static let maxTopicBytes = 256
    private(set) var calls = 0
    private(set) var bytes = 0

    mutating func enter(_ size: Int) -> Bool {
        guard calls < Self.maxCalls, bytes + size <= Self.maxBytes else { return false }
        calls += 1
        bytes += size
        return true
    }

    mutating func leave(_ size: Int) {
        calls -= 1
        bytes -= size
    }
}

/// Keeps only the newest value while one delivery is scheduled.
struct ChannelLatest<Value> {
    private var value: Value?
    private var scheduled = false

    /// True when the caller must schedule a delivery.
    mutating func put(_ next: Value) -> Bool {
        value = next
        defer { scheduled = true }
        return !scheduled
    }

    mutating func take() -> Value? {
        defer { value = nil; scheduled = false }
        return value
    }

    mutating func reset() { value = nil; scheduled = false }
}
