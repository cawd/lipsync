import Foundation

/// Encodes nil as null, as the contract requires.
@propertyWrapper
struct BridgeNullable<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    var wrappedValue: Value?
    init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        wrappedValue = c.decodeNil() ? nil : try c.decode(Value.self)
    }
    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        if let wrappedValue { try c.encode(wrappedValue) } else { try c.encodeNil() }
    }
}

enum BridgeJSON {
    /// A dictionary tree for the native module bridge.
    static func object(_ value: some Encodable) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(value),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

struct BridgePolicy: Codable, Equatable, Sendable {
    var autoDiscover = true
    var autoReconnect = true

    private static let discoverKey = "LipSync.autoDiscover"
    private static let reconnectKey = "LipSync.autoReconnect"

    init(autoDiscover: Bool = true, autoReconnect: Bool = true) {
        self.autoDiscover = autoDiscover
        self.autoReconnect = autoReconnect
    }

    init(defaults: UserDefaults) {
        autoDiscover = defaults.object(forKey: Self.discoverKey) as? Bool ?? true
        autoReconnect = defaults.object(forKey: Self.reconnectKey) as? Bool ?? true
    }

    func save(to defaults: UserDefaults) {
        defaults.set(autoDiscover, forKey: Self.discoverKey)
        defaults.set(autoReconnect, forKey: Self.reconnectKey)
    }

    /// Whether native code may connect without being asked.
    func allowsAutomatic(remembersMac: Bool, inProgress: Bool) -> Bool {
        inProgress || (remembersMac ? autoReconnect : autoDiscover)
    }
}

struct BridgeSnapshot: Codable, Equatable, Sendable {
    struct Capture: Codable, Equatable, Sendable {
        var state = "idle"
        @BridgeNullable var error: String? = nil
        var tracked = false
    }
    struct Failure: Codable, Equatable, Sendable {
        var code: String
        var message: String
        @BridgeNullable var retryAfterMs: Double? = nil
    }
    struct UpdateRequired: Codable, Equatable, Sendable {
        var device: String
        var message: String
        var hasStoreLink: Bool
    }
    struct Link: Codable, Equatable, Sendable {
        var state = "stopped"
        var hasPeer = false
        var connected = false
        var reconnecting = false
        @BridgeNullable var failure: Failure? = nil
        @BridgeNullable var updateRequired: UpdateRequired? = nil
    }
    struct Prompt: Codable, Equatable, Sendable {
        var id: String
        var macName: String
        var code: String
        var approvedHere: Bool
        var approvedOnMac: Bool
        var replacesSavedMac: Bool
    }
    struct Issue: Codable, Equatable, Sendable {
        var code: String
        var message: String
    }
    struct SavedMac: Codable, Equatable, Sendable {
        var id: String
        var name: String
    }
    struct Pairing: Codable, Equatable, Sendable {
        /// Most recent first. The first is the one in use.
        var macs: [SavedMac] = []
        var remembersMac = false
        var paused = false
        var discovering = false
        var searching = false
        var skippedMac = false
        var waitingForSavedMac = false
        var canResumeSavedMac = false
        @BridgeNullable var prompt: Prompt? = nil
        @BridgeNullable var storageIssue: Issue? = nil
    }
    struct Reading: Codable, Equatable, Sendable {
        var phase = "unavailable"
        @BridgeNullable var mode: String? = nil
        @BridgeNullable var origin: String? = nil
        @BridgeNullable var id: Int? = nil
        var continuous = false
        var canStart = false
        @BridgeNullable var startedAt: Double? = nil
    }
    struct Format: Codable, Equatable, Sendable {
        var id: Int
        var side: Int
        var views: Int
        var fps: Int
    }
    struct Session: Codable, Equatable, Sendable {
        var protocolVersion: Int
        var features: [String]
        var macAppVersion: String
        var legacy: Bool
        var capture: Format
        var macPreview = false
    }
    struct Settings: Codable, Equatable, Sendable {
        var values: [String: Double] = [:]
        @BridgeNullable var notice: String? = nil
    }

    var seq = 0
    var app = "active"
    var capture = Capture()
    var link = Link()
    var pairing = Pairing()
    var reading = Reading()
    @BridgeNullable var session: Session? = nil
    var settings = Settings()
    var policy = BridgePolicy()
}

struct BridgeCaption: Codable, Equatable, Sendable {
    @BridgeNullable var readingId: Int? = nil
    var text = ""
    var final = false
}

/// Follows one reading across the stream's phases.
struct BridgeReadingTracker {
    enum Link { case unavailable, ready, starting, active, finishing }
    enum Input { case idle, holding, locked, disabled }

    private var reading = BridgeSnapshot.Reading()
    private var counter = 0
    private var open = false
    private var pending: (phoneStarted: Bool, continuous: Bool)?

    /// The local ID of the latest reading, kept for its caption.
    var latestID: Int? { counter == 0 ? nil : counter }

    /// The stream accepted a reading. May arrive before or after the phase change.
    mutating func began(phoneStarted: Bool, continuous: Bool) {
        if open {
            reading.origin = phoneStarted ? "phone" : "mac"
            reading.continuous = continuous
        } else {
            pending = (phoneStarted, continuous)
        }
    }

    mutating func update(link: Link, input: Input, continuousByDefault: Bool, now: Double) -> BridgeSnapshot.Reading {
        switch link {
        case .unavailable, .ready:
            open = false
            reading = BridgeSnapshot.Reading()
            reading.phase = link == .ready ? "ready" : "unavailable"
            reading.canStart = link == .ready && input == .idle
            if link == .unavailable { pending = nil }
        case .starting, .active:
            if !open {
                open = true
                counter += 1
                reading = BridgeSnapshot.Reading()
                reading.id = counter
                reading.startedAt = now
                let fromPhone = pending?.phoneStarted ?? (link == .starting || input == .holding)
                reading.origin = fromPhone ? "phone" : "mac"
                reading.continuous = pending?.continuous ?? continuousByDefault
                pending = nil
            }
            reading.phase = link == .starting ? "starting" : "active"
            reading.mode = switch input {
            case .holding: "hold"
            case .locked: "handsFree"
            case .idle, .disabled: nil
            }
        case .finishing:
            open = false
            pending = nil
            reading.phase = "finishing"
            reading.mode = nil
            reading.canStart = false
        }
        return reading
    }
}
