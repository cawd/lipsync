import CryptoKit
import Foundation
import Synchronization

/// Development and public builds never discover or pair with each other.
enum PairingChannel: String, CaseIterable, Sendable {
    case release, lab

    static let current = resolve(stamped: Bundle.main.object(forInfoDictionaryKey: "LipSyncChannel") as? String,
                                 bundleID: Bundle.main.bundleIdentifier)

    /// The stamped channel wins. Builds without one keep the original
    /// service, so pairings saved by earlier builds still reconnect.
    static func resolve(stamped: String?, bundleID: String?) -> PairingChannel {
        if let stamped, let channel = PairingChannel(rawValue: stamped) { return channel }
        return bundleID?.hasSuffix(".lab") == true ? .lab : .release
    }

    var appName: String { self == .lab ? "LipSync Lab" : "LipSync" }
    /// Bonjour limits service names to 15 characters.
    var serviceType: String { self == .lab ? "_lipsync-lab._tcp" : "_lipsync._tcp" }
}

/// Where to get the iPhone app, from `LipSyncAppStoreURL`.
struct InstallLink: Equatable, Sendable {
    enum Store: Sendable { case appStore, testFlight }
    let url: URL
    let store: Store
    var storeName: String { store == .appStore ? "App Store" : "TestFlight" }

    static let configured = InstallLink(UpdateRequirement.configuredAppStore)

    init?(_ text: String?) {
        guard let text, text.utf8.count <= 512, let url = URL(string: text, encodingInvalidCharacters: false),
              url.scheme == "https", url.user() == nil, url.password() == nil, url.port == nil,
              url.fragment == nil else { return nil }
        let parts = url.path().split(separator: "/")
        switch url.host() {
        case "apps.apple.com":
            guard let last = parts.last, last.hasPrefix("id"), last.count > 2,
                  last.dropFirst(2).allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            store = .appStore
        case "testflight.apple.com":
            guard parts.count == 2, parts[0] == "join", url.query() == nil,
                  parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
            store = .testFlight
        default: return nil
        }
        self.url = url
    }
}

/// How a Mac introduces itself. Anyone can claim a name, so only the
/// matching code proves which Mac answered.
struct MacIdentity: Equatable, Sendable {
    static let maxNameBytes = 64
    static let maxNameLength = 40
    /// Random for each launch. Lets an iPhone skip a Mac the user declined.
    let id: Data
    let name: String

    init(id: Data = NearbyPairing.random(16), name: String) {
        self.id = id
        self.name = Self.clean(name)
    }

    static func clean(_ name: String) -> String {
        let kept = name.unicodeScalars.filter { scalar in
            if scalar.properties.isWhitespace { return true }
            return switch scalar.properties.generalCategory {
            case .control, .privateUse, .unassigned, .surrogate: false
            // Keep the joiner emoji use, drop direction overrides.
            case .format: scalar.value == 0x200D
            default: true
            }
        }
        var result = String(String.UnicodeScalarView(kept)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        result = String(result.prefix(maxNameLength))
        while result.utf8.count > maxNameBytes { result.removeLast() }
        result = result.trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? "Mac" : result
    }
}

/// First pairing between nearby devices, with a committed six-digit code.
///
/// 1. Mac → iPhone   `LSPairHi1`      Mac ID
/// 2. iPhone → Mac   `LSPairCommit1`  SHA-256 of the iPhone's key and nonce
/// 3. Mac → iPhone   `LSPairKey1`     Mac key, nonce, ID and name
/// 4. iPhone → Mac   `LSPairOpen1`    iPhone key and nonce
/// 5. iPhone → Mac   `LSPairAllow1`   proof and consent, once the user allows
/// 6. Mac → iPhone   `LSPairOK1`      proof, in answer while setup is open
///
/// Each side fixes its contribution before it sees the other's, so neither
/// can search for a key that yields chosen digits. Steps 5 and 6 may arrive
/// in either order; earlier Macs sent theirs after a click. There is no fallback to an older exchange.
final class NearbyPairing {
    enum Failure: Error, Equatable { case unexpected, malformed, downgrade, commitment, proof }

    enum End: UInt8, Sendable {
        case cancelled = 1
        /// The user said this isn't their device.
        case declined = 2
        case busy = 3
        case limited = 4
        case timedOut = 5
        case cameraDenied = 6
        case failed = 7
    }

    private enum Step: String {
        case hello = "LSPairHi1", commit = "LSPairCommit1", key = "LSPairKey1", open = "LSPairOpen1"
        case ok = "LSPairOK1", allow = "LSPairAllow1", end = "LSPairEnd1"
        var prefix: Data { Data(rawValue.utf8) }
    }

    private enum Stage { case start, greeted, committed, revealed, comparing, done, failed }

    static let servicePrefix = "pair-"
    static func pairingServiceName() -> String { servicePrefix + UUID().uuidString }
    /// Marks an iPhone that is waiting for a new Mac.
    static func isPairingService(_ name: String) -> Bool { name.hasPrefix(servicePrefix) }

    static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    static func isGreeting(_ payload: Data) -> Bool { payload.starts(with: Step.hello.prefix) }
    static func isCommitment(_ payload: Data) -> Bool { payload.starts(with: Step.commit.prefix) }
    static func isOpening(_ payload: Data) -> Bool { payload.starts(with: Step.open.prefix) }
    static func isApproval(_ payload: Data) -> Bool { payload.starts(with: Step.allow.prefix) }
    static func isEnd(_ payload: Data) -> Bool { payload.starts(with: Step.end.prefix) }

    let channel: ReadingChannel
    private let role: ReadingRole
    private let domain: PairingChannel
    private let nonce: Data
    private var stage = Stage.start
    private var localHello = Data()
    private var commitment = Data()
    private var transcript = Data()
    private(set) var mac: MacIdentity?
    private(set) var code: String?
    private(set) var approvedHere = false
    private(set) var approvedThere = false

    var isComplete: Bool { approvedHere && approvedThere }
    var isComparing: Bool { stage == .comparing }

    /// Only tests pass a fixed nonce.
    init(role: ReadingRole, offer: ProtocolOffer = .current, domain: PairingChannel = .current,
         mac: MacIdentity? = nil, nonce: Data? = nil, fixedKey: Data? = nil) {
        self.role = role
        self.domain = domain
        self.mac = role == .mac ? mac ?? MacIdentity(name: "Mac") : nil
        self.nonce = nonce ?? Self.random(32)
        channel = ReadingChannel(role: role, offer: offer, fixedKey: fixedKey)
    }

    // MARK: Framing

    private static func frame(_ payload: Data) -> Data {
        (try? ReadingWire.header(forPayloadSize: payload.count)).map { $0 + payload } ?? Data()
    }

    private static func packet(_ step: Step, _ body: Data) -> Data { frame(step.prefix + body) }

    private func body(_ payload: Data, _ step: Step, count: ClosedRange<Int>) throws -> Data {
        guard payload.starts(with: step.prefix) else { throw Failure.unexpected }
        let body = Data(payload.dropFirst(step.prefix.count))
        guard count.contains(body.count) else { throw Failure.malformed }
        return body
    }

    private func body(_ payload: Data, _ step: Step, count: Int) throws -> Data {
        try body(payload, step, count: count...count)
    }

    /// Any error ends this exchange for good.
    private func step<T>(_ role: ReadingRole, _ expected: Stage, _ work: () throws -> T) throws -> T {
        do {
            guard self.role == role, stage == expected else { throw Failure.unexpected }
            return try work()
        } catch {
            stage = .failed
            throw error
        }
    }

    private func checkHello(_ hello: Data) throws {
        let bytes = Data(hello)
        guard bytes.count == 35, bytes[0] == 1, bytes[1] == 0, bytes[2] == 0 else { throw Failure.malformed }
        // Every build with this exchange negotiates.
        guard bytes[34] & 0x80 != 0 else { throw Failure.downgrade }
    }

    private var context: Data { Data("LipSync nearby pairing v1 \(domain.rawValue)\0".utf8) }

    private func commit(hello: Data, nonce: Data) -> Data {
        Data(SHA256.hash(data: context + Data("commit".utf8) + hello + nonce))
    }

    private func settle(commitment: Data, key: Data, open: Data) throws {
        var hash = SHA256()
        hash.update(data: context)
        for part in [commitment, key, open] {
            hash.update(data: Data([UInt8(part.count >> 8), UInt8(part.count & 0xFF)]))
            hash.update(data: part)
        }
        transcript = Data(hash.finalize())
        code = try channel.bindPairing(transcript)
        stage = .comparing
    }

    // MARK: Exchange

    func greet() throws -> Data {
        try step(.mac, .start) {
            stage = .greeted
            return Self.packet(.hello, mac!.id)
        }
    }

    /// The ID of the Mac asking to pair, before any key is exchanged.
    static func greeter(_ payload: Data) -> Data? {
        guard isGreeting(payload), payload.count == Step.hello.prefix.count + 16 else { return nil }
        return Data(payload.suffix(16))
    }

    private var greetedBy = Data()

    func commit(to greeting: Data) throws -> Data {
        try step(.phone, .start) {
            greetedBy = try body(greeting, .hello, count: 16)
            localHello = try channel.pairingHello()
            commitment = commit(hello: localHello, nonce: nonce)
            stage = .committed
            return Self.packet(.commit, commitment)
        }
    }

    func reveal(after payload: Data) throws -> Data {
        try step(.mac, .greeted) {
            commitment = try body(payload, .commit, count: 32)
            let mac = mac!
            keyBody = try channel.pairingHello() + nonce + mac.id + Data(mac.name.utf8)
            stage = .revealed
            return Self.packet(.key, keyBody)
        }
    }

    private var keyBody = Data()

    func open(after payload: Data) throws -> Data {
        try step(.phone, .committed) {
            let key = try body(payload, .key, count: 84...(83 + MacIdentity.maxNameBytes))
            let hello = Data(key.prefix(35)), id = Data(key[67..<83])
            try checkHello(hello)
            guard id == greetedBy, let name = String(data: key.dropFirst(83), encoding: .utf8) else {
                throw Failure.malformed
            }
            try channel.agreeForPairing(hello)
            mac = MacIdentity(id: id, name: name)
            let open = localHello + nonce
            try settle(commitment: commitment, key: key, open: open)
            return Self.packet(.open, open)
        }
    }

    func accept(opening payload: Data) throws {
        try step(.mac, .revealed) {
            let open = try body(payload, .open, count: 67)
            let hello = Data(open.prefix(35))
            guard commit(hello: hello, nonce: Data(open.suffix(32))) == commitment else { throw Failure.commitment }
            try checkHello(hello)
            try channel.agreeForPairing(hello)
            try settle(commitment: commitment, key: keyBody, open: open)
        }
    }

    /// The iPhone calls this after the user confirms. The Mac answers that
    /// approval while its setup page shows the digits.
    func approve() throws -> Data {
        try step(role, .comparing) {
            guard !approvedHere else { throw Failure.unexpected }
            approvedHere = true
            let proof = try channel.pairingProof()
            if role == .mac {
                try finishIfComplete()
                return Self.packet(.ok, proof)
            }
            try channel.confirmPairing()
            let consent = try channel.packet(.allowCaptions).dropFirst(ReadingWire.headerSize)
            if isComplete { stage = .done }
            return Self.packet(.allow, proof + consent)
        }
    }

    func acceptApproval(_ payload: Data) throws {
        try step(role, .comparing) {
            guard !approvedThere else { throw Failure.unexpected }
            let answer = role == .mac ? try body(payload, .allow, count: 33...128) : try body(payload, .ok, count: 32)
            do { try channel.verifyPairingProof(answer.prefix(32)) } catch { throw Failure.proof }
            approvedThere = true
            if role == .mac {
                try channel.confirmPairing()
                guard case .allowCaptions = try channel.receive(answer.dropFirst(32)) else { throw Failure.malformed }
                if isComplete { stage = .done }
            } else {
                try finishIfComplete()
            }
        }
    }

    private func finishIfComplete() throws {
        if isComplete { stage = .done }
    }

    // MARK: Ending early

    /// Before keys are agreed an ending is only a hint. It can do no more
    /// than closing the connection would.
    static func end(_ reason: End) -> Data { packet(.end, Data([reason.rawValue])) }

    func end(_ reason: End) -> Data {
        guard code != nil, let proof = try? channel.pairingProof() else { return Self.end(reason) }
        let tag = HMAC<SHA256>.authenticationCode(for: Self.endContext(reason.rawValue), using: SymmetricKey(data: proof))
        return Self.packet(.end, Data([reason.rawValue]) + Data(tag))
    }

    private static func endContext(_ reason: UInt8) -> Data { Data("end".utf8) + [reason] }

    /// Nil when the packet is malformed or forged.
    func endReason(_ payload: Data) -> End? {
        guard Self.isEnd(payload) else { return nil }
        let body = Data(payload.dropFirst(Step.end.prefix.count))
        guard let raw = body.first else { return nil }
        if code != nil {
            guard body.count == 33, let proof = try? channel.peerPairingProof(),
                  HMAC<SHA256>.isValidAuthenticationCode(body.dropFirst(), authenticating: Self.endContext(raw),
                                                         using: SymmetricKey(data: proof)) else { return nil }
        } else if body.count != 1 && body.count != 33 {
            return nil
        }
        return End(rawValue: raw) ?? .failed
    }
}

/// Bounds how often a stranger can try for matching digits. Each exchange
/// that lets the other side learn a code counts until a pairing succeeds.
final class PairingLimiter: Sendable {
    static let shared = PairingLimiter(defaults: .standard)
    private static let key = "LipSync.pairingAttempts"

    let limit: Int
    let window: TimeInterval
    private let attempts: Mutex<[Double]>
    private nonisolated(unsafe) let defaults: UserDefaults?

    init(limit: Int = 10, window: TimeInterval = 15 * 60, defaults: UserDefaults? = nil) {
        self.limit = limit
        self.window = window
        self.defaults = defaults
        attempts = Mutex(defaults?.array(forKey: Self.key) as? [Double] ?? [])
    }

    private func recent(_ list: [Double], _ now: Double) -> [Double] {
        // A clock moved backwards must not extend the wait indefinitely.
        list.map { min($0, now) }.filter { now - $0 < window }
    }

    /// Seconds until another attempt is allowed, or nil if one is now.
    func wait(now: Date = .now) -> TimeInterval? {
        let time = now.timeIntervalSince1970
        return attempts.withLock { list in
            let live = recent(list, time)
            guard live.count >= limit, let oldest = live.sorted().dropFirst(live.count - limit).first else { return nil }
            return oldest + window - time
        }
    }

    func record(now: Date = .now) -> Bool {
        let time = now.timeIntervalSince1970
        return attempts.withLock { list in
            list = recent(list, time)
            guard list.count < limit else { return false }
            list.append(time)
            defaults?.set(list, forKey: Self.key)
            return true
        }
    }

    func reset() {
        attempts.withLock { list in
            list = []
            defaults?.removeObject(forKey: Self.key)
        }
    }

    static func message(wait: TimeInterval?) -> String {
        let minutes = max(1, Int(((wait ?? 60) / 60).rounded(.up)))
        return "Too many pairing attempts. Try again in \(minutes) minute\(minutes == 1 ? "" : "s")."
    }
}
