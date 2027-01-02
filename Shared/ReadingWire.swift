import CryptoKit
import Foundation
import Synchronization

enum ReadingRole: Sendable { case mac, phone }

/// Only for the private, out-of-band handoff between the Mac and development Clip.
enum SetupKey {
    static func decode(_ text: String) -> Data? {
        guard text.utf8.count == 64, text.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return nil }
        var bytes = Data()
        var rest = text[...]
        while !rest.isEmpty {
            guard let byte = UInt8(rest.prefix(2), radix: 16) else { return nil }
            bytes.append(byte)
            rest = rest.dropFirst(2)
        }
        return bytes
    }
}

enum ReadingMessage: Equatable, Sendable {
    case hello(studyMode: Bool)
    case allow
    case allowCaptions
    case begin(UInt64, studyMode: Bool)
    case stop(UInt64)
    case renew(UInt64)
    case caption(holdID: UInt64, text: String, final: Bool)
    case sample(holdID: UInt64, sequence: UInt64, timestamp: Double,
                fitGeneration: UInt16, cropPair: Data)
    case reject(UInt64)
    case end(UInt64)
    case requestStart
    case ready
    /// Nil generation marks a lost face. Send only motion needed by the pill.
    case tracking(timestamp: Double, generation: UInt16?, activity: Float, opening: Float, lateral: Float)
    case preview(Bool)
    /// One complete LSF1 packet, including its header and optional topology.
    case mesh(Data)
    /// Sent by a phone that accepts the continuous offer in a begin ID,
    /// before any sample of that hold.
    case acceptContinuous(UInt64)
    /// The phone gesture became hands-free. Only on an accepted hold.
    case lock(UInt64)
    /// The Mac's offer and the phone's reply. Each is the first record its
    /// sender writes after approval on a channel that negotiates.
    case negotiate(ProtocolOffer)
    /// Optional. Replaces the tunables and notice the phone is using.
    case settings(PhoneSettings)
    /// An optional message this build doesn't know. Receivers skip it.
    case unknown(tag: UInt8, body: Data)
}

/// Framing and authenticated transport for paired visual-reading sessions.
/// USB can still transport the original LSF1 frames separately.
enum ReadingWire {
    static let headerSize = 8
    // The reader's input. The wire itself follows the negotiated format.
    static let cropWidth = CaptureFormat.v1.side
    static let cropBytes = CaptureFormat.v1.sampleBytes
    static let maxCaptionBytes = 4096
    /// A longer gap between samples, or a new track, starts a separate run.
    static let maxSampleGap = CaptureFormat.v1.maxGap

    // Older peers reject unknown tags and any change to the handshake, but
    // treat hold IDs as opaque. A marked ID offers continuous readings and
    // leaves 32 random bits. Only a phone that understands it answers.
    private static let offerMark: UInt64 = 0x4C53_4331 << 32
    static func continuousHoldID() -> UInt64 { offerMark | UInt64.random(in: 1...UInt64(UInt32.max)) }
    static func offersContinuous(_ id: UInt64) -> Bool { id & 0xFFFF_FFFF_0000_0000 == offerMark }
    // A second alignment adds a face/mouth pair and one quality byte.
    // Only study mode authorizes storage, regardless of sample length.
    static func sampleBytes(study: Bool, dual: Bool = false) -> Int {
        study || dual ? 2 * cropBytes + 1 : cropBytes
    }
    // Keep both original hello values. Older peers reject the new value.
    private enum Mode: UInt8 { case live = 0, study = 1, liveDual = 2 }
    private static let magic = Data("LSR1".utf8)
    private static let maxPayload = 64 * 1024
    private enum WireError: Error { case badHeader, badPayload, notPaired, badPairing, sequenceGap, badHold }

    // Tags from 128 up are optional. An older peer skips those it doesn't
    // know. Unknown tags below 128 still end the connection.
    static let firstOptionalTag: UInt8 = 128
    static let maxExtensionBytes = 8 * 1024
    /// Later versions may append this much to a fixed-length message.
    static let maxExtraFieldBytes = 1024

    static func isReading(_ header: Data) -> Bool {
        header.count == headerSize && header.starts(with: magic)
    }

    static func payloadSize(_ header: Data) throws -> Int {
        guard isReading(header) else { throw WireError.badHeader }
        let size = header.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        guard (1...maxPayload).contains(size) else { throw WireError.badHeader }
        return size
    }

    static func header(forPayloadSize size: Int) throws -> Data {
        guard (1...maxPayload).contains(size) else { throw WireError.badHeader }
        var result = magic
        append(UInt32(size), to: &result)
        return result
    }

    // These pre-hello packets only ask the Mac to load its reader or signal
    // that setup failed. Neither is accepted as a hello or grants consent.
    static let pairingRequestPayload = Data("pair".utf8)
    static let pairingUnavailablePayload = Data("unavailable".utf8)

    static func pairingRequest() -> Data { frameHandshake(pairingRequestPayload) }
    static func pairingUnavailable() -> Data { frameHandshake(pairingUnavailablePayload) }

    // Reconnection is a separate, live-only handshake. No stable identifier
    // or stored credential is sent on the connection.
    private static let offer = Data("LSResume1".utf8)
    private static let reply = Data("LSReply1".utf8)
    private static let approval = Data("LSApprove1".utf8)
    static func isResumeOffer(_ payload: Data) -> Bool { payload.starts(with: offer) }
    static func isResumeApproval(_ payload: Data) -> Bool { payload.starts(with: approval) }

    private static func frameHandshake(_ payload: Data) -> Data {
        (try? header(forPayloadSize: payload.count)).map { $0 + payload } ?? Data()
    }

    /// One channel per TCP connection. Both peers exchange `hello()`, compare
    /// `fingerprint`, and call `confirmPairing()` only after the user confirms.
    /// Every subsequent packet is AES-GCM protected with independent keys by direction.
    final class Channel {
        private let role: ReadingRole
        private let privateKey: Curve25519.KeyAgreement.PrivateKey
        private let localOffer: ProtocolOffer?
        private var peerNegotiates = false
        private var sentOffer = false
        private var receivedOffer = false
        /// Nil until both offers are exchanged, and on older links.
        private(set) var outcome: ProtocolOutcome?
        private var remotePublicKey: Curve25519.KeyAgreement.PublicKey?
        private var sendKey: SymmetricKey?
        private var receiveKey: SymmetricKey?
        private var isConfirmed = false
        private var sendCounter: UInt64 = 0
        private var receiveCounter: UInt64 = 0
        private var mode: Mode?
        private var sentHello = false
        private var pairFingerprint: String?
        private var binding: Data?
        private var reconnecting = false
        private var enrolling = false
        private var transcript: Data?
        private var expectedSample: [UInt64: UInt64] = [:]
        private var outgoingSample: [UInt64: UInt64] = [:]
        private var outgoingHold: UInt64?
        private var incomingHold: UInt64?
        private var lastClosedOutgoingHold: UInt64?
        private var lastClosedIncomingHold: UInt64?
        private(set) var captions = false
        private var captionHold: UInt64?
        private var meshPermitted = false
        private var continuousHold: UInt64?
        /// Both peers agreed to renew this hold and bridge brief gaps in it.
        func isContinuous(_ id: UInt64) -> Bool { continuousHold == id }

        /// Without an offer the channel behaves like builds before negotiation.
        /// Only compatibility tests pass a fixed key.
        init(role: ReadingRole, offer: ProtocolOffer? = nil, fixedKey: Data? = nil) {
            self.role = role
            localOffer = offer
            privateKey = fixedKey.flatMap { try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }
                ?? Curve25519.KeyAgreement.PrivateKey()
        }

        /// Both peers offered to negotiate. The offers themselves travel
        /// inside the encrypted channel.
        var negotiates: Bool { localOffer != nil && peerNegotiates && mode == .live }
        var agreement: ProtocolAgreement? {
            if case .agreed(let agreement) = outcome { return agreement }
            return nil
        }
        var captureFormat: CaptureFormat { agreement?.capture ?? .v1 }
        private var continuousByDefault: Bool { agreement?.supports(.continuous) == true }
        private var expectedBytes: Int {
            agreement.map(\.capture.sampleBytes) ?? sampleBytes(study: mode == .study, dual: dual)
        }

        // Builds before negotiation reject any change to the hello, but
        // X25519 ignores the top bit of a public key. Setting it announces
        // negotiation. The marked bytes salt every derived key, so removing
        // the bit in transit breaks the session.
        private var publicKey: Data {
            var key = Data(privateKey.publicKey.rawRepresentation)
            if localOffer != nil && mode == .live { key[31] |= 0x80 }
            return key
        }

        private func settle(with peer: ProtocolOffer) {
            guard let localOffer, sentOffer, receivedOffer else { return }
            outcome = ProtocolOutcome.negotiate(mac: role == .mac ? localOffer : peer,
                                                phone: role == .mac ? peer : localOffer, seenBy: role)
        }

        /// The offer this channel was created with, ready to send.
        func negotiate(recorded: Data? = nil) throws -> Data {
            guard let localOffer else { throw WireError.badPairing }
            return try packet(.negotiate(localOffer), recorded: recorded)
        }

        private var peerOffer: ProtocolOffer?

        private func checkSettled(_ message: ReadingMessage) throws {
            guard negotiates, agreement == nil else { return }
            switch message {
            case .negotiate, .allowCaptions: return
            default: throw WireError.notPaired
            }
        }

        var fingerprint: String? {
            pairFingerprint
        }

        var dual: Bool { mode == .study || mode == .liveDual }

        /// Persist only a separately derived credential after live approval.
        /// Session keys, counters and comparison codes never leave the channel.
        var approvedCredential: Data? {
            isConfirmed && captions && (!reconnecting || enrolling) ? binding : nil
        }

        func resumeOffer(enrolling: Bool = false) throws -> Data {
            guard role == .phone, !sentHello, mode == nil else { throw WireError.badPairing }
            reconnecting = true
            self.enrolling = enrolling
            return frameHandshake(offer + hello().dropFirst(headerSize))
        }

        // Bind each proof to this connection's fresh key agreement and its
        // direction. The shared Keychain credential cannot act as a session key.
        private func challenge(_ sender: ReadingRole) throws -> Data {
            guard reconnecting, mode == .live, let binding else { throw WireError.badPairing }
            if let transcript {
                return Data(("LipSync nearby pairing v1" + (sender == .mac ? " Mac" : " iPhone")).utf8)
                    + transcript + binding
            }
            let context = enrolling ? "LipSync setup v1" : "LipSync reconnect v1"
            let label = context + (sender == .mac ? " Mac" : " iPhone")
            return Data(label.utf8) + binding
        }

        private func proof(using credential: Data) throws -> Data {
            guard credential.count == 32 else { throw WireError.badPairing }
            return Data(HMAC<SHA256>.authenticationCode(for: try challenge(role),
                                                         using: SymmetricKey(data: credential)))
        }

        private func verify(_ tag: Data, using credential: Data) throws {
            guard credential.count == 32,
                  try HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating:
                    challenge(role == .mac ? .phone : .mac), using: SymmetricKey(data: credential))
            else { throw WireError.badPairing }
        }

        func resumeReply(to payload: Data, using credential: Data, enrolling: Bool = false) throws -> Data {
            guard role == .mac, !sentHello, mode == nil, payload.starts(with: offer),
                  case .hello(false) = try receive(payload.dropFirst(offer.count)), !dual
            else { throw WireError.badPairing }
            reconnecting = true
            self.enrolling = enrolling
            let response = hello().dropFirst(headerSize)
            return try frameHandshake(reply + response + proof(using: credential))
        }

        func resumeApproval(for payload: Data, using credential: Data) throws -> Data {
            guard role == .phone, reconnecting, !isConfirmed, payload.starts(with: reply),
                  payload.count == reply.count + 35 + 32,
                  case .hello(false) = try receive(payload.dropFirst(reply.count).dropLast(32))
            else { throw WireError.badPairing }
            try verify(payload.suffix(32), using: credential)
            try confirmPairing()
            let permission = try packet(.allowCaptions).dropFirst(headerSize)
            return try frameHandshake(approval + proof(using: credential) + permission)
        }

        func acceptResume(_ payload: Data, using credential: Data) throws {
            guard role == .mac, reconnecting, !isConfirmed, payload.starts(with: approval),
                  payload.count > approval.count + 32 else { throw WireError.badPairing }
            let body = payload.dropFirst(approval.count)
            try verify(body.prefix(32), using: credential)
            try confirmPairing()
            guard case .allowCaptions = try receive(body.dropFirst(32)) else { throw WireError.badPairing }
        }

        // Steps of the committed exchange in NearbyPairing. Each runs once.
        func pairingHello() throws -> Data {
            guard !sentHello, mode == nil, localOffer != nil else { throw WireError.badPairing }
            return Data(hello().dropFirst(headerSize))
        }

        func agreeForPairing(_ peerHello: Data) throws {
            guard sentHello, mode == .live, remotePublicKey == nil, !reconnecting,
                  case .hello(false) = try receive(peerHello), !dual, negotiates
            else { throw WireError.badPairing }
            reconnecting = true
            enrolling = true
        }

        /// Fixes the exchange and returns the six digits both screens show.
        func bindPairing(_ digest: Data) throws -> String {
            guard enrolling, transcript == nil, !isConfirmed, digest.count == 32, let binding
            else { throw WireError.badPairing }
            transcript = digest
            let value = SHA256.hash(data: Data("LipSync nearby code v1".utf8) + digest + binding)
                .prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } % 1_000_000
            return String(format: "%06llu", value)
        }

        private var pairingKey: Data {
            get throws {
                guard transcript != nil, let binding else { throw WireError.badPairing }
                return binding
            }
        }
        func pairingProof() throws -> Data { try proof(using: pairingKey) }
        func verifyPairingProof(_ tag: Data) throws { try verify(tag, using: pairingKey) }
        func peerPairingProof() throws -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: try challenge(role == .mac ? .phone : .mac),
                                                 using: SymmetricKey(data: try pairingKey)))
        }

        func hello(studyMode: Bool = false, dual: Bool = false) -> Data {
            let requested: Mode = studyMode ? .study : (dual ? .liveDual : .live)
            guard !sentHello, mode == nil || mode == requested else { return Data() }
            mode = requested
            sentHello = true
            var payload = Data([1, 0, requested.rawValue])
            payload.append(publicKey)
            return frameHandshake(payload)
        }

        func confirmPairing() throws {
            guard sentHello, sendKey != nil, receiveKey != nil else { throw WireError.notPaired }
            isConfirmed = true
        }

        /// Only compatibility tests pass `recorded`, to replay an older encoding.
        func packet(_ message: ReadingMessage, recorded: Data? = nil) throws -> Data {
            guard isConfirmed, sendKey != nil else { throw WireError.notPaired }
            try checkSettled(message)
            try validateOutgoing(message)
            return try seal(recorded ?? encodeMessage(message))
        }

        /// Seals bytes as they are. Only tests call this directly.
        func seal(_ plaintext: Data) throws -> Data {
            guard isConfirmed, let key = sendKey else { throw WireError.notPaired }
            let nonce = makeNonce(counter: sendCounter, role: role)
            let counter = littleEndian(sendCounter)
            let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: magic + counter)
            var payload = counter
            payload.append(sealed.ciphertext)
            payload.append(sealed.tag)
            let framed = try ReadingWire.header(forPayloadSize: payload.count) + payload
            sendCounter &+= 1
            return framed
        }

        /// Pass the LSR1 payload (the bytes after its eight-byte header).
        func receive(_ rawPayload: Data) throws -> ReadingMessage {
            // Data slices can retain a non-zero start index; normalize before indexing.
            let payload = Data(rawPayload)
            if remotePublicKey == nil {
                guard payload.count == 35, payload[0] == 1, payload[1] == 0,
                      let received = Mode(rawValue: payload[2]), mode == nil || mode == received else {
                    throw WireError.badPairing
                }
                mode = received
                let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: payload.dropFirst(3))
                remotePublicKey = publicKey
                let secret = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
                let local = self.publicKey
                let remote = Data(payload.dropFirst(3))
                peerNegotiates = remote[31] & 0x80 != 0
                let phoneKey = role == .phone ? local : remote
                let macKey = role == .mac ? local : remote
                let salt = phoneKey + macKey
                if received == .live {
                    let pairing = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                        sharedInfo: Data("LipSync ReadingWire pairing v1".utf8), outputByteCount: 32)
                    binding = pairing.withUnsafeBytes { Data($0) }
                }
                let phoneToMac = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                    sharedInfo: Data("LipSync ReadingWire phone-to-mac".utf8), outputByteCount: 32)
                let macToPhone = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                    sharedInfo: Data("LipSync ReadingWire mac-to-phone".utf8), outputByteCount: 32)
                sendKey = role == .phone ? phoneToMac : macToPhone
                receiveKey = role == .phone ? macToPhone : phoneToMac
                let fingerprintKey = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                    sharedInfo: Data("LipSync ReadingWire fingerprint \(received.rawValue)".utf8), outputByteCount: 32)
                let digest = SHA256.hash(data: fingerprintKey.withUnsafeBytes { Data($0) })
                let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 100_000_000
                pairFingerprint = String(format: "%08u", value)
                return .hello(studyMode: received == .study)
            }

            guard isConfirmed, let key = receiveKey, payload.count >= 8 + 16 else { throw WireError.notPaired }
            let counter = payload.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            guard counter == receiveCounter else { throw WireError.sequenceGap }
            let nonce = makeNonce(counter: counter, role: role == .phone ? .mac : .phone)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: payload.dropFirst(8).dropLast(16),
                                            tag: payload.suffix(16))
            let plaintext = try AES.GCM.open(box, using: key, authenticating: magic + payload.prefix(8))
            let message = try decodeMessage(plaintext, agreement: agreement)
            try checkSettled(message)
            try validateIncoming(message)
            receiveCounter &+= 1
            return message
        }

        private func validateOutgoing(_ message: ReadingMessage) throws {
            switch message {
            case .hello: throw WireError.badPayload
            case .allow:
                guard role == .phone else { throw WireError.badPayload }
            case .allowCaptions:
                guard role == .phone, mode == .live else { throw WireError.badPayload }
                captions = true
            case .tracking, .mesh:
                guard role == .phone, captions else { throw WireError.notPaired }
                try validateSensor(message)
            case .preview(let enabled):
                guard role == .mac, captions else { throw WireError.notPaired }
                // Already-sent frames may cross unsubscribe on a duplex stream.
                if enabled { meshPermitted = true }
            case .requestStart:
                guard role == .phone, mode == .live, incomingHold == nil else { throw WireError.badHold }
            case .ready:
                guard role == .mac, mode == .live, outgoingHold == nil else { throw WireError.badHold }
                captionHold = nil
            case let .begin(id, study):
                guard role == .mac, outgoingHold == nil, study == (mode == .study) else { throw WireError.badHold }
                outgoingHold = id
                continuousHold = continuousByDefault ? id : nil
                if captions { captionHold = id }
                expectedSample[id] = 0
            case let .renew(id):
                guard role == .mac, captions, outgoingHold == id else { throw WireError.badHold }
            case let .caption(id, text, final):
                guard role == .mac, captionHold == id,
                      final == (outgoingHold == nil) || (!final && continuousHold == id),
                      text.utf8.count <= maxCaptionBytes else { throw WireError.badHold }
                if final { captionHold = nil }
            case let .acceptContinuous(id):
                guard role == .phone, captions, incomingHold == id, continuousHold == nil, agreement == nil,
                      offersContinuous(id), outgoingSample[id] == 0 else { throw WireError.badHold }
                continuousHold = id
            case let .lock(id):
                guard role == .phone, incomingHold == id, continuousHold == id else { throw WireError.badHold }
            case let .stop(id):
                guard role == .mac, outgoingHold == id || lastClosedOutgoingHold == id else {
                    throw WireError.badHold
                }
            case let .sample(id, sequence, timestamp, _, data):
                guard role == .phone, incomingHold == id,
                      timestamp.isFinite, timestamp >= 0,
                      data.count == expectedBytes else { throw WireError.badPayload }
                let expected = outgoingSample[id, default: 0]
                guard sequence == expected else { throw WireError.sequenceGap }
                outgoingSample[id] = expected &+ 1
            case let .end(id), let .reject(id):
                guard role == .phone, incomingHold == id else { throw WireError.badHold }
                incomingHold = nil
                lastClosedIncomingHold = id
                outgoingSample[id] = nil
            case let .negotiate(sent):
                guard negotiates, captions, !sentOffer, sent == localOffer,
                      role == .mac || receivedOffer else { throw WireError.badPairing }
                sentOffer = true
                if let peerOffer { settle(with: peerOffer) }
            case .settings:
                guard role == .mac, agreement?.supports(.settings) == true else { throw WireError.badPayload }
            case let .unknown(tag, body):
                guard agreement != nil, tag >= firstOptionalTag, body.count <= maxExtensionBytes
                else { throw WireError.badPayload }
            }
        }

        private func validateIncoming(_ message: ReadingMessage) throws {
            switch message {
            case .hello: throw WireError.badPayload
            case .allow:
                guard role == .mac else { throw WireError.badPayload }
            case .allowCaptions:
                guard role == .mac, mode == .live else { throw WireError.badPayload }
                captions = true
            case .tracking, .mesh:
                guard role == .mac, captions else { throw WireError.notPaired }
                try validateSensor(message)
            case .preview(let enabled):
                guard role == .phone, captions else { throw WireError.notPaired }
                meshPermitted = enabled
            case .requestStart:
                // A desktop hold may have begun while this request was in flight.
                guard role == .mac, mode == .live else { throw WireError.badHold }
            case .ready:
                guard role == .phone, mode == .live, incomingHold == nil else { throw WireError.badHold }
                captionHold = nil
            case let .begin(id, study):
                guard role == .phone, incomingHold == nil, study == (mode == .study) else { throw WireError.badHold }
                incomingHold = id
                continuousHold = continuousByDefault ? id : nil
                if captions { captionHold = id }
                outgoingSample[id] = 0
            case let .renew(id):
                // A local release may cross a renewal or draft on the wire.
                guard role == .phone, captionHold == id else { throw WireError.badHold }
            case let .caption(id, _, final):
                guard role == .phone, captionHold == id, !final || incomingHold == nil else {
                    throw WireError.badHold
                }
                if final { captionHold = nil }
            case let .acceptContinuous(id):
                guard role == .mac, captions, outgoingHold == id, continuousHold == nil, agreement == nil,
                      offersContinuous(id), expectedSample[id] == 0 else { throw WireError.badHold }
                continuousHold = id
            case let .lock(id):
                guard role == .mac, outgoingHold == id, continuousHold == id else { throw WireError.badHold }
            case let .stop(id):
                guard role == .phone, incomingHold == id || lastClosedIncomingHold == id else {
                    throw WireError.badHold
                }
            case let .sample(id, sequence, timestamp, _, data):
                guard role == .mac, outgoingHold == id,
                      timestamp.isFinite, timestamp >= 0,
                      data.count == expectedBytes else { throw WireError.badPayload }
                let expected = expectedSample[id, default: 0]
                guard sequence == expected else { throw WireError.sequenceGap }
                expectedSample[id] = expected &+ 1
            case let .end(id), let .reject(id):
                guard role == .mac, outgoingHold == id else { throw WireError.badHold }
                outgoingHold = nil
                lastClosedOutgoingHold = id
                expectedSample[id] = nil
            case let .negotiate(received):
                guard negotiates, captions, !receivedOffer,
                      role == .phone || sentOffer else { throw WireError.badPairing }
                receivedOffer = true
                peerOffer = received
                settle(with: received)
            case .settings:
                guard role == .phone, agreement?.supports(.settings) == true else { throw WireError.badPayload }
            case .unknown:
                guard agreement != nil else { throw WireError.badPayload }
            }
        }

        private func validateSensor(_ message: ReadingMessage) throws {
            switch message {
            case let .tracking(time, generation, activity, opening, lateral):
                guard time.isFinite, time >= 0, (0...1).contains(activity),
                      (0...1).contains(opening), (-1...1).contains(lateral),
                      generation != nil || (activity == 0 && opening == 0 && lateral == 0)
                else { throw WireError.badPayload }
            case .mesh(let frame):
                // FaceWire checks the inner frame and cached topology at the receiver.
                // Leave room in the outer payload for counter, message tag and GCM tag.
                guard meshPermitted, !frame.isEmpty, frame.count <= maxPayload - 8 - 1 - 16
                else { throw WireError.badPayload }
            default: throw WireError.badPayload
            }
        }
    }

    private static func encodeMessage(_ message: ReadingMessage) throws -> Data {
        var data = Data()
        switch message {
        case let .hello(study): data.append(6); data.append(study ? 1 : 0)
        case .allow: data.append(0)
        case let .begin(id, study): data.append(1); append(id, to: &data); data.append(study ? 1 : 0)
        case let .stop(id): data.append(2); append(id, to: &data)
        case let .sample(id, sequence, timestamp, generation, cropPair):
            guard timestamp.isFinite, timestamp >= 0 else { throw WireError.badPayload }
            data.append(3); append(id, to: &data); append(sequence, to: &data)
            append(timestamp, to: &data); append(generation, to: &data); data.append(cropPair)
        case let .reject(id): data.append(4); append(id, to: &data)
        case let .end(id): data.append(5); append(id, to: &data)
        case .requestStart: data.append(7)
        case .ready: data.append(8)
        case .allowCaptions: data.append(9)
        case let .renew(id): data.append(10); append(id, to: &data)
        case let .caption(id, text, final):
            data.append(11)
            append(id, to: &data)
            data.append(final ? 1 : 0)
            data.append(contentsOf: text.utf8)
        case let .tracking(time, generation, activity, opening, lateral):
            data.append(12)
            append(time, to: &data)
            if let generation {
                append(generation, to: &data)
                append(activity, to: &data)
                append(opening, to: &data)
                append(lateral, to: &data)
            }
        case .preview(let enabled):
            data.append(13)
            data.append(enabled ? 1 : 0)
        case .mesh(let frame):
            data.append(14)
            data.append(frame)
        case let .acceptContinuous(id): data.append(15); append(id, to: &data)
        case let .lock(id): data.append(16); append(id, to: &data)
        case let .negotiate(offer): data = try encodeExtension(17, offer)
        case let .settings(settings): data = try encodeExtension(128, settings)
        case let .unknown(tag, body): data.append(tag); data.append(body)
        }
        return data
    }

    private static func encodeExtension(_ tag: UInt8, _ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(value)
        guard body.count <= maxExtensionBytes else { throw WireError.badPayload }
        return Data([tag]) + body
    }

    private static func decodeMessage(_ data: Data, agreement: ProtocolAgreement? = nil) throws -> ReadingMessage {
        guard let tag = data.first else { throw WireError.badPayload }
        var offset = 1
        func read<T: BitwiseCopyable>(_ type: T.Type) throws -> T {
            let end = offset + MemoryLayout<T>.size
            guard end <= data.count else { throw WireError.badPayload }
            defer { offset = end }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        }
        let message: ReadingMessage
        switch tag {
        case 0: message = .allow
        case 1:
            let id = try read(UInt64.self), study = try read(UInt8.self)
            guard study <= 1 else { throw WireError.badPayload }
            message = .begin(id, studyMode: study == 1)
        case 2: message = .stop(try read(UInt64.self))
        case 3:
            let id = try read(UInt64.self), sequence = try read(UInt64.self)
            let timestamp = try read(Double.self), generation = try read(UInt16.self)
            let sizes = agreement.map { [$0.capture.sampleBytes] } ?? [cropBytes, sampleBytes(study: true)]
            guard timestamp.isFinite, timestamp >= 0, sizes.contains(data.count - offset) else { throw WireError.badPayload }
            message = .sample(holdID: id, sequence: sequence, timestamp: timestamp,
                              fitGeneration: generation, cropPair: data.subdata(in: offset..<data.count))
            offset = data.count
        case 4: message = .reject(try read(UInt64.self))
        case 5: message = .end(try read(UInt64.self))
        case 6:
            let study = try read(UInt8.self)
            guard study <= 1 else { throw WireError.badPayload }
            message = .hello(studyMode: study == 1)
        case 7: message = .requestStart
        case 8: message = .ready
        case 9: message = .allowCaptions
        case 10: message = .renew(try read(UInt64.self))
        case 11:
            let id = try read(UInt64.self), final = try read(UInt8.self)
            guard final <= 1, data.count - offset <= maxCaptionBytes,
                  let text = String(bytes: data[offset...], encoding: .utf8) else { throw WireError.badPayload }
            message = .caption(holdID: id, text: text, final: final == 1)
            offset = data.count
        case 12:
            let time = try read(Double.self)
            if offset == data.count {
                message = .tracking(timestamp: time, generation: nil, activity: 0, opening: 0, lateral: 0)
            } else {
                message = .tracking(timestamp: time, generation: try read(UInt16.self),
                                    activity: try read(Float.self), opening: try read(Float.self),
                                    lateral: try read(Float.self))
            }
        case 13:
            let enabled = try read(UInt8.self)
            guard enabled <= 1 else { throw WireError.badPayload }
            message = .preview(enabled == 1)
        case 14:
            message = .mesh(data.subdata(in: offset..<data.count))
            offset = data.count
        case 15: message = .acceptContinuous(try read(UInt64.self))
        case 16: message = .lock(try read(UInt64.self))
        case 17:
            let body = data.subdata(in: offset..<data.count)
            guard body.count <= maxExtensionBytes else { throw WireError.badPayload }
            message = .negotiate(try JSONDecoder().decode(ProtocolOffer.self, from: body))
            offset = data.count
        case 128... where agreement != nil:
            let body = data.subdata(in: offset..<data.count)
            guard body.count <= maxExtensionBytes else { throw WireError.badPayload }
            if tag == 128 && agreement?.supports(.settings) == true {
                message = .settings(try JSONDecoder().decode(PhoneSettings.self, from: body))
            } else {
                message = .unknown(tag: tag, body: body)
            }
            offset = data.count
        default: throw WireError.badPayload
        }
        // Tracking without a face is told apart by its length alone.
        if agreement != nil, tag != 12, data.count - offset <= maxExtraFieldBytes { offset = data.count }
        guard offset == data.count else { throw WireError.badPayload }
        return message
    }

    private static func makeNonce(counter: UInt64, role: ReadingRole) -> AES.GCM.Nonce {
        var bytes = Data(role == .phone ? [0x50, 0x48, 0x4f, 0x4e] : [0x4d, 0x41, 0x43, 0x21])
        bytes.append(littleEndian(counter))
        return try! AES.GCM.Nonce(data: bytes)
    }

    private static func littleEndian(_ value: UInt64) -> Data {
        var result = Data(); append(value, to: &result); return result
    }

    private static func append<T: BitwiseCopyable>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
    }
}

typealias ReadingChannel = ReadingWire.Channel

/// The contract between the phone's camera and the Mac's reader. A released
/// format never changes. Any other size, framing or rate needs a new ID.
struct CaptureFormat: Equatable, Sendable {
    let id: Int
    /// Each view is a square of 8-bit grayscale pixels, face first, then lips.
    let side: Int
    let views: Int
    let framesPerSecond: Int
    /// The slowest sustained rate the phone accepts.
    let minimumFramesPerSecond: Double
    /// A longer gap between samples, or a new track, starts a separate run.
    let maxGap: Double
    /// Framing. The face view is the central `side` of a virtual square of
    /// `faceFrame` pixels that spans `faceScale` times the face's extent.
    let faceScale: Float
    let faceFrame: Float
    /// Distance between the eyes in pixels of the lip view.
    let lipEyeDistance: Float

    var sampleBytes: Int { side * side * views }

    static let v1 = CaptureFormat(id: 1, side: 88, views: 2, framesPerSecond: 25,
                                  minimumFramesPerSecond: 23, maxGap: 0.09,
                                  faceScale: 1.6, faceFrame: 96, lipEyeDistance: 54.3)
    /// Formats this build can produce or read.
    static let supported = [v1]
}

enum ProtocolFeature: String, CaseIterable, Sendable {
    /// Every hold is renewable and survives brief gaps in tracking.
    case continuous
    /// The Mac may send `PhoneSettings`.
    case settings
    /// Both sides exchange `ScriptChannel` messages.
    case jsChannel
}

/// What one peer supports. `version` and `minimumVersion` are permanent, so
/// any two builds can still tell which of them needs an update.
struct ProtocolOffer: Codable, Equatable, Sendable {
    /// Builds from before negotiation speak version 1.
    static let legacyVersion = 1
    static let currentVersion = 2

    var version: Int
    var minimumVersion: Int
    var features: [String]
    var captureFormats: [Int]
    var appVersion: String
    /// Sent by the Mac, so an iPhone build can link to a later listing.
    var updateURL: String?
    /// Sent by the Mac so the iPhone can label its saved pairing.
    var macName: String?

    static let current = ProtocolOffer()
    static let legacy = ProtocolOffer(version: legacyVersion, minimumVersion: legacyVersion,
                                      features: [], captureFormats: [CaptureFormat.v1.id], appVersion: "")

    static var installedVersion: String {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String else { return "dev" }
        guard let build = info?["CFBundleVersion"] as? String else { return version }
        return "\(version) (\(build))"
    }

    init(version: Int = currentVersion, minimumVersion: Int = legacyVersion,
         features: [String] = ProtocolFeature.allCases.map(\.rawValue),
         captureFormats: [Int] = CaptureFormat.supported.map(\.id),
         appVersion: String = ProtocolOffer.installedVersion,
         updateURL: String? = UpdateRequirement.configuredAppStore) {
        self.version = version
        self.minimumVersion = minimumVersion
        self.features = features
        self.captureFormats = captureFormats
        self.appVersion = appVersion
        self.updateURL = updateURL
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        minimumVersion = try values.decode(Int.self, forKey: .minimumVersion)
        guard minimumVersion >= 1, minimumVersion <= version else {
            throw DecodingError.dataCorruptedError(forKey: .minimumVersion, in: values,
                                                   debugDescription: "Invalid version range")
        }
        // A future build may reshape these. The versions above still decide.
        features = (try? values.decode([String].self, forKey: .features)) ?? []
        captureFormats = (try? values.decode([Int].self, forKey: .captureFormats)) ?? []
        appVersion = String(((try? values.decode(String.self, forKey: .appVersion)) ?? "").prefix(64))
        updateURL = try? values.decode(String.self, forKey: .updateURL)
        macName = try? values.decode(String.self, forKey: .macName)
    }
}

struct ProtocolAgreement: Equatable, Sendable {
    let version: Int
    let features: Set<String>
    let capture: CaptureFormat
    let peerAppVersion: String
    var macName: String? = nil

    func supports(_ feature: ProtocolFeature) -> Bool { features.contains(feature.rawValue) }
}

struct UpdateRequirement: Equatable, Sendable {
    /// The device that needs a newer LipSync.
    let device: ReadingRole
    let appStore: URL?

    /// Set `LipSyncAppStoreURL` in Info.plist once the listing exists.
    static let configuredAppStore = Bundle.main.object(forInfoDictionaryKey: "LipSyncAppStoreURL") as? String

    var message: String {
        device == .phone ? "Update LipSync on your iPhone." : "Update LipSync on your Mac."
    }

    /// Only App Store and TestFlight links are ever opened.
    static func appStoreLink(_ text: String?) -> URL? {
        guard let text, text.utf8.count <= 512, let url = URL(string: text),
              url.scheme == "https", url.host() == "apps.apple.com" || url.host() == "testflight.apple.com"
        else { return nil }
        return url
    }
}

enum ProtocolOutcome: Equatable, Sendable {
    case agreed(ProtocolAgreement)
    case updateRequired(UpdateRequirement)

    /// Both peers run this on the same two offers and reach the same result.
    static func negotiate(mac: ProtocolOffer, phone: ProtocolOffer,
                          seenBy role: ReadingRole = .mac) -> ProtocolOutcome {
        func update(_ device: ReadingRole) -> ProtocolOutcome {
            let link = device == .phone
                ? UpdateRequirement.appStoreLink(mac.updateURL) ?? UpdateRequirement.appStoreLink(phone.updateURL)
                : nil
            return .updateRequired(UpdateRequirement(device: device, appStore: link))
        }
        let version = min(mac.version, phone.version)
        if version < mac.minimumVersion { return update(.phone) }
        if version < phone.minimumVersion { return update(.mac) }
        let shared = Set(mac.captureFormats).intersection(phone.captureFormats)
        guard let capture = CaptureFormat.supported.filter({ shared.contains($0.id) }).max(by: { $0.id < $1.id })
        else {
            return update((phone.captureFormats.max() ?? 0) > (mac.captureFormats.max() ?? 0) ? .mac : .phone)
        }
        return .agreed(ProtocolAgreement(version: version,
                                         features: Set(mac.features).intersection(phone.features),
                                         capture: capture,
                                         peerAppVersion: role == .mac ? phone.appVersion : mac.appVersion,
                                         macName: role == .phone ? mac.macName : nil))
    }
}

/// Values and text the Mac controls on a connected iPhone. The phone ignores
/// names it doesn't know and clamps the rest to limits fixed in its build.
struct PhoneSettings: Codable, Equatable, Sendable {
    enum Tunable: String, CaseIterable, Sendable {
        /// Seconds a hold lasts without renewal. The Mac renews every two.
        case leaseSeconds
        /// Samples queued during a Wi-Fi stall. The Mac's inbox holds 128.
        case queuedSamples
        /// Slowest sustained capture rate, in frames per second.
        case minimumFramesPerSecond
        /// Seconds to wait for a result without progress.
        case finishTimeoutSeconds

        var range: ClosedRange<Double> {
            switch self {
            case .leaseSeconds: 6...30
            case .queuedSamples: 10...60
            case .minimumFramesPerSecond: 15...24
            case .finishTimeoutSeconds: 120...900
            }
        }

        var standard: Double {
            switch self {
            case .leaseSeconds: 8
            case .queuedSamples: 50
            case .minimumFramesPerSecond: CaptureFormat.v1.minimumFramesPerSecond
            case .finishTimeoutSeconds: 275
            }
        }
    }

    static let maxNoticeLength = 200
    var values: [String: Double] = [:]
    /// Plain text shown on the iPhone while it waits for a reading.
    var notice: String?

    init(values: [String: Double] = [:], notice: String? = nil) {
        self.values = values
        self.notice = notice
    }

    subscript(_ tunable: Tunable) -> Double {
        get {
            guard let value = values[tunable.rawValue], value.isFinite else { return tunable.standard }
            return min(max(value, tunable.range.lowerBound), tunable.range.upperBound)
        }
        set { values[tunable.rawValue] = newValue }
    }

    var shownNotice: String? {
        let text = (notice ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(Self.maxNoticeLength))
    }

    private struct Name: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        notice = try? container.decode(String.self, forKey: .notice)
        guard let entries = try? container.nestedContainer(keyedBy: Name.self, forKey: .values) else { return }
        for key in entries.allKeys {
            if let value = try? entries.decode(Double.self, forKey: key) { values[key.stringValue] = value }
        }
    }
}

// MARK: - Script channel

/// Any JSON value, as carried by `ScriptChannel`.
enum ChannelJSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([ChannelJSON])
    case object([String: ChannelJSON])

    static let maxDepth = 64
    /// Values in one message, counting arrays and objects. Bounds decoding time.
    static let maxValues = 32_768

    subscript(_ key: String) -> ChannelJSON? {
        if case .object(let fields) = self { return fields[key] }
        return nil
    }
    var string: String? { if case .string(let value) = self { value } else { nil } }
    var number: Double? { if case .number(let value) = self { value } else { nil } }
    var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    var array: [ChannelJSON]? { if case .array(let value) = self { value } else { nil } }
    var object: [String: ChannelJSON]? { if case .object(let value) = self { value } else { nil } }

    /// Converts Foundation values. Nil for anything JSON can't express.
    init?(foundation value: Any?, depth: Int = 0) {
        guard depth <= Self.maxDepth else { return nil }
        guard let value else { self = .null; return }
        switch value {
        case is NSNull: self = .null
        case let text as String: self = .string(text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { self = .bool(number.boolValue); return }
            let double = number.doubleValue
            guard double.isFinite else { return nil }
            self = .number(double)
        case let items as [Any]:
            var result = [ChannelJSON]()
            result.reserveCapacity(items.count)
            for item in items {
                guard let next = ChannelJSON(foundation: item, depth: depth + 1) else { return nil }
                result.append(next)
            }
            self = .array(result)
        case let fields as [String: Any]:
            var result = [String: ChannelJSON](minimumCapacity: fields.count)
            for (key, item) in fields {
                guard let next = ChannelJSON(foundation: item, depth: depth + 1) else { return nil }
                result[key] = next
            }
            self = .object(result)
        default: return nil
        }
    }

    var foundation: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let items): items.map(\.foundation)
        case .object(let fields): fields.mapValues(\.foundation)
        }
    }

    fileprivate func write(to out: inout [UInt8], depth: Int) -> Bool {
        var budget = Self.maxValues
        return write(to: &out, depth: depth, budget: &budget)
    }

    private func write(to out: inout [UInt8], depth: Int, budget: inout Int) -> Bool {
        budget -= 1
        guard budget >= 0, depth <= Self.maxDepth, out.count <= ScriptChannel.maxMessageBytes else { return false }
        switch self {
        case .null: out.append(contentsOf: "null".utf8)
        case .bool(let value): out.append(contentsOf: (value ? "true" : "false").utf8)
        case .number(let value):
            guard value.isFinite else { return false }
            if value == value.rounded(), abs(value) < 9_007_199_254_740_992 {
                out.append(contentsOf: String(Int64(value)).utf8)
            } else {
                out.append(contentsOf: value.description.utf8)
            }
        case .string(let value): Self.write(value, to: &out)
        case .array(let items):
            out.append(0x5B)
            for (index, item) in items.enumerated() {
                if index > 0 { out.append(0x2C) }
                guard item.write(to: &out, depth: depth + 1, budget: &budget) else { return false }
            }
            out.append(0x5D)
        case .object(let fields):
            out.append(0x7B)
            for (index, key) in fields.keys.sorted().enumerated() {
                if index > 0 { out.append(0x2C) }
                Self.write(key, to: &out)
                out.append(0x3A)
                guard fields[key]!.write(to: &out, depth: depth + 1, budget: &budget) else { return false }
            }
            out.append(0x7D)
        }
        return out.count <= ScriptChannel.maxMessageBytes
    }

    fileprivate static func write(_ text: String, to out: inout [UInt8]) {
        let hex = Array("0123456789abcdef".utf8)
        out.append(0x22)
        for byte in text.utf8 {
            switch byte {
            case 0x22, 0x5C: out.append(0x5C); out.append(byte)
            case 0x0A: out.append(0x5C); out.append(0x6E)
            case 0x0D: out.append(0x5C); out.append(0x72)
            case 0x09: out.append(0x5C); out.append(0x74)
            case 0..<0x20: out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
            default: out.append(byte)
            }
        }
        out.append(0x22)
    }
}

extension ChannelJSON: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
                       ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
                       ExpressibleByDictionaryLiteral {
    init(nilLiteral: ()) { self = .null }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .number(Double(value)) }
    init(floatLiteral value: Double) { self = .number(value) }
    init(stringLiteral value: String) { self = .string(value) }
    init(arrayLiteral elements: ChannelJSON...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, ChannelJSON)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

struct ChannelMessage: Equatable, Sendable {
    let topic: String
    let data: ChannelJSON
}

/// Messages between the Mac and the scripted iPhone interface. They travel
/// as optional records, only on sessions that agreed to `.jsChannel`.
/// Nothing here throws: bad input is dropped and the session continues.
enum ScriptChannel {
    static let tag: UInt8 = 200
    static let rawTags: ClosedRange<UInt8> = 201...255
    static let version: UInt8 = 1
    /// version, flags, then little-endian UInt16 id, index and count.
    static let headerSize = 8
    static let maxMessageBytes = 256 * 1024
    static let maxChunkBytes = ReadingWire.maxExtensionBytes - headerSize
    static let maxChunks = 1024
    static let maxTopicBytes = 256
    static let maxReassembling = 4
    /// Seconds a partial message may wait for its next chunk.
    static let timeout = 10.0
    static let bytesPerSecond = 64.0 * 1024
    static let burstBytes = 256.0 * 1024
    static let maxFeatures = 32

    static func carries(_ tag: UInt8) -> Bool { tag >= Self.tag }

    static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// `js.` followed by 1 to 40 of a-z, 0-9, `.` and `-`.
    static func isFeature(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (4...43).contains(bytes.count), bytes.starts(with: "js.".utf8) else { return false }
        return bytes.dropFirst(3).allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 46 || $0 == 45
        }
    }

    /// Valid, distinct names in their given order.
    static func features(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return Array(names.filter { isFeature($0) && seen.insert($0).inserted }.prefix(maxFeatures))
    }

    static func encode(topic: String, data: ChannelJSON) -> Data? {
        guard (1...maxTopicBytes).contains(topic.utf8.count) else { return nil }
        var out = Array(#"{"topic":"#.utf8)
        ChannelJSON.write(topic, to: &out)
        out.append(contentsOf: #","data":"#.utf8)
        guard data.write(to: &out, depth: 0) else { return nil }
        out.append(0x7D)
        return out.count <= maxMessageBytes ? Data(out) : nil
    }

    /// Checks depth and size before the parser builds anything. `envelope`
    /// allows for the wrapper object and its topic.
    static func isBounded(_ json: Data, envelope: Bool) -> Bool {
        guard !json.isEmpty, json.count <= maxMessageBytes else { return false }
        return json.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            // A container may itself sit at the deepest level.
            let limit = ChannelJSON.maxDepth + 1 + (envelope ? 1 : 0)
            var budget = ChannelJSON.maxValues + (envelope ? 2 : 0)
            var depth = 0, inString = false, escaped = false, inScalar = false
            var stringStart = false
            for byte in bytes {
                if inString {
                    if escaped { escaped = false }
                    else if byte == 0x5C { escaped = true }
                    else if byte == 0x22 { inString = false; stringStart = true }
                    continue
                }
                switch byte {
                case 0x20, 0x09, 0x0A, 0x0D: inScalar = false
                case 0x3A:
                    // The string before a colon was a key.
                    if stringStart { budget += 1 }
                    stringStart = false
                    inScalar = false
                case 0x2C: stringStart = false; inScalar = false
                case 0x5D, 0x7D: depth -= 1; stringStart = false; inScalar = false
                case 0x5B, 0x7B:
                    depth += 1
                    budget -= 1
                    stringStart = false
                    inScalar = false
                case 0x22:
                    budget -= 1
                    inString = true
                    stringStart = false
                    inScalar = false
                default:
                    if !inScalar { budget -= 1; inScalar = true }
                    stringStart = false
                }
                if depth > limit || budget < -1 { return false }
            }
            return budget >= 0
        }
    }

    static func decode(_ payload: Data) -> ChannelMessage? {
        guard isBounded(payload, envelope: true),
              String(validating: payload, as: UTF8.self) != nil,
              let parsed = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let topic = parsed["topic"] as? String, (1...maxTopicBytes).contains(topic.utf8.count),
              let body = parsed["data"], let data = ChannelJSON(foundation: body)
        else { return nil }
        return ChannelMessage(topic: topic, data: data)
    }

    /// Encodes a message whose data is already JSON text.
    static func encode(topic: String, json: String) -> Data? {
        guard (1...maxTopicBytes).contains(topic.utf8.count), json.utf8.count <= maxMessageBytes else { return nil }
        let bytes = Data(json.utf8)
        guard isBounded(bytes, envelope: false),
              let parsed = try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed),
              let data = ChannelJSON(foundation: parsed) else { return nil }
        return encode(topic: topic, data: data)
    }

    /// The canonical JSON text of one value.
    static func text(_ value: ChannelJSON) -> String? {
        var out = [UInt8]()
        return value.write(to: &out, depth: 0) ? String(decoding: out, as: UTF8.self) : nil
    }

    enum Kind: UInt8, Sendable {
        case chunk = 0
        /// Several whole messages: `count` entries of a UInt16 length and bytes.
        case batch = 1
        /// From the Mac. `id` is the low 16 bits of the records it has read.
        case receipt = 2
    }

    /// Records the iPhone may have sent beyond the Mac's latest receipt.
    /// This caps how much of the Mac's 128-record inbox the channel can use.
    static let window = 16
    static let receiptInterval = 8
    static let maxBatch = 64

    static func chunk(id: UInt16, index: UInt16, count: UInt16, _ bytes: Data, kind: Kind = .chunk) -> Data {
        var record = Data(capacity: headerSize + bytes.count)
        record.append(version)
        record.append(kind.rawValue)
        for field in [id, index, count] { appendField(field, to: &record) }
        record.append(bytes)
        return record
    }

    fileprivate static func appendField(_ field: UInt16, to record: inout Data) {
        record.append(UInt8(truncatingIfNeeded: field))
        record.append(UInt8(truncatingIfNeeded: field >> 8))
    }

    fileprivate static func field(_ record: Data, _ at: Int) -> UInt16 {
        let start = record.startIndex + at
        return UInt16(record[start]) | UInt16(record[start + 1]) << 8
    }

    static func receipt(_ total: UInt16) -> Data { chunk(id: total, index: 0, count: 0, Data(), kind: .receipt) }

    static func receiptTotal(_ record: Data) -> UInt16? {
        guard record.count == headerSize, record[record.startIndex] == version,
              record[record.startIndex + 1] == Kind.receipt.rawValue,
              field(record, 4) == 0, field(record, 6) == 0 else { return nil }
        return field(record, 2)
    }

    /// Splits one encoded message into records for tag 200.
    static func chunks(_ payload: Data, id: UInt16, size: Int = maxChunkBytes) -> [Data]? {
        guard !payload.isEmpty, payload.count <= maxMessageBytes, (1...maxChunkBytes).contains(size) else { return nil }
        let count = (payload.count + size - 1) / size
        guard count <= maxChunks else { return nil }
        return (0..<count).map { index in
            let start = payload.startIndex + index * size
            return chunk(id: id, index: UInt16(index), count: UInt16(count),
                         payload[start..<min(start + size, payload.endIndex)])
        }
    }

    struct Reassembler: Sendable {
        private struct Partial {
            let id: UInt16
            let count: UInt16
            var next: UInt16
            var updated: Double
            var bytes: Data
        }
        private var partials = [Partial]()
        var pending: Int { partials.count }

        init() {}

        /// Every payload this record completes.
        mutating func receiveAll(_ record: Data, now: Double = ScriptChannel.now) -> [Data] {
            guard record.count > headerSize, record[record.startIndex + 1] == Kind.batch.rawValue else {
                return receive(record, now: now).map { [$0] } ?? []
            }
            let count = Int(field(record, 6))
            guard record.count <= ReadingWire.maxExtensionBytes, record[record.startIndex] == version,
                  field(record, 4) == 0, (1...maxBatch).contains(count) else { return [] }
            var result = [Data]()
            var offset = headerSize
            for _ in 0..<count {
                guard offset + 2 <= record.count else { return [] }
                let length = Int(field(record, offset))
                offset += 2
                guard length > 0, offset + length <= record.count else { return [] }
                let start = record.startIndex + offset
                result.append(Data(record[start..<start + length]))
                offset += length
            }
            return offset == record.count ? result : []
        }

        /// Returns the payload once its last chunk arrives.
        mutating func receive(_ record: Data, now: Double = ScriptChannel.now) -> Data? {
            partials.removeAll { now - $0.updated > timeout }
            guard record.count > headerSize, record.count <= ReadingWire.maxExtensionBytes else { return nil }
            let head = [UInt8](record.prefix(headerSize))
            let id = field(record, 2), index = field(record, 4), count = field(record, 6)
            let slot = partials.firstIndex { $0.id == id }
            guard head[0] == version, head[1] == Kind.chunk.rawValue, count >= 1, Int(count) <= maxChunks,
                  index < count else {
                if let slot { partials.remove(at: slot) }
                return nil
            }
            let bytes = record.dropFirst(headerSize)
            if index == 0 {
                if let slot { partials.remove(at: slot) }
                if count == 1 { return Data(bytes) }
                // The oldest partial message is the likeliest to be abandoned.
                if partials.count == maxReassembling { partials.removeFirst() }
                partials.append(Partial(id: id, count: count, next: 1, updated: now, bytes: Data(bytes)))
                return nil
            }
            guard let slot else { return nil }
            guard partials[slot].count == count, partials[slot].next == index,
                  partials[slot].bytes.count + bytes.count <= maxMessageBytes else {
                partials.remove(at: slot)
                return nil
            }
            partials[slot].bytes.append(bytes)
            partials[slot].next += 1
            partials[slot].updated = now
            guard partials[slot].next == count else { return nil }
            return partials.remove(at: slot).bytes
        }
    }

    struct Allowance: Sendable {
        /// Keeps a flood of tiny messages from crowding out samples.
        static let minimumCost = 256
        let rate: Double
        let burst: Double
        private var left: Double
        private var refilled: Double?

        init(rate: Double = bytesPerSecond, burst: Double = burstBytes) {
            self.rate = rate
            self.burst = burst
            left = burst
        }

        /// Receivers allow twice what a sender may use, so traffic bunched
        /// up by a stall still passes.
        static var receiving: Allowance { Allowance(rate: 2 * bytesPerSecond, burst: 2 * burstBytes) }

        func covers(_ bytes: Int, now: Double = ScriptChannel.now) -> Bool {
            Double(max(bytes, Self.minimumCost)) <= available(now)
        }

        private func available(_ now: Double) -> Double {
            guard let refilled else { return left }
            return min(burst, left + max(0, now - refilled) * rate)
        }

        mutating func take(_ bytes: Int, now: Double = ScriptChannel.now) -> Bool {
            left = available(now)
            refilled = now
            let cost = Double(max(bytes, Self.minimumCost))
            guard cost <= left else { return false }
            left -= cost
            return true
        }
    }

    /// Outgoing records of one session, admitted whole and released one at a time.
    struct Outbox: Sendable {
        struct Record: Equatable, Sendable {
            let tag: UInt8
            let body: Data
            /// One whole message that may share a record with its neighbors.
            var whole = false
        }
        static let maxQueued = 256

        private var queue = [Record]()
        private var head = 0
        private var allowance = Allowance()
        private var nextID: UInt16 = 0
        private var sent: UInt16 = 0
        private var confirmed: UInt16 = 0
        var chunkSize = maxChunkBytes
        var maxRawBytes = ReadingWire.maxExtensionBytes

        init(chunkSize: Int = maxChunkBytes, maxRawBytes: Int = ReadingWire.maxExtensionBytes) {
            self.chunkSize = chunkSize
            self.maxRawBytes = maxRawBytes
        }

        var count: Int { queue.count - head }
        var isEmpty: Bool { count == 0 }
        var unconfirmed: Int { Int(sent &- confirmed) }
        var windowOpen: Bool { unconfirmed < window }

        /// Whether a message of about this size would be admitted now.
        func admits(_ bytes: Int, now: Double = ScriptChannel.now) -> Bool {
            count < Self.maxQueued && allowance.covers(bytes, now: now)
        }

        private mutating func admit(_ records: Int, bytes: Int, now: Double) -> Bool {
            count + records <= Self.maxQueued && allowance.take(bytes, now: now)
        }

        mutating func enqueue(message payload: Data, now: Double = ScriptChannel.now) -> Bool {
            guard let parts = chunks(payload, id: nextID, size: chunkSize),
                  admit(parts.count, bytes: payload.count, now: now) else { return false }
            nextID &+= 1
            queue.append(contentsOf: parts.map { Record(tag: tag, body: $0, whole: parts.count == 1) })
            return true
        }

        /// One record as given. Tag 200 is accepted for callers that chunk themselves.
        mutating func enqueue(tag: UInt8, body: Data, now: Double = ScriptChannel.now) -> Bool {
            guard carries(tag), body.count <= (tag == ScriptChannel.tag ? ReadingWire.maxExtensionBytes : maxRawBytes),
                  tag != ScriptChannel.tag || receiptTotal(body) == nil,
                  admit(1, bytes: body.count, now: now) else { return false }
            queue.append(Record(tag: tag, body: Data(body)))
            return true
        }

        private mutating func pop() -> Record {
            let record = queue[head]
            head += 1
            if head == queue.count { queue.removeAll(keepingCapacity: true); head = 0 }
            else if head > 64 { queue.removeFirst(head); head = 0 }
            return record
        }

        /// The next record. Waiting small messages leave together.
        mutating func next() -> Record? {
            guard head < queue.count else { return nil }
            sent &+= 1
            let first = pop()
            guard first.whole, head < queue.count, queue[head].whole else { return first }
            var size = first.body.count - headerSize + 2
            var taken = 1
            while head + taken - 1 < queue.count, taken < maxBatch {
                let candidate = queue[head + taken - 1]
                let more = candidate.body.count - headerSize + 2
                guard candidate.whole, size + more <= chunkSize else { break }
                size += more
                taken += 1
            }
            guard taken > 1 else { return first }
            var body = Data(capacity: size)
            func add(_ record: Record) {
                appendField(UInt16(record.body.count - headerSize), to: &body)
                body.append(record.body.dropFirst(headerSize))
            }
            add(first)
            for _ in 1..<taken { add(pop()) }
            return Record(tag: tag, body: chunk(id: field(first.body, 2), index: 0, count: UInt16(taken), body,
                                                kind: .batch))
        }

        /// False for a receipt that confirms nothing new.
        mutating func confirm(_ total: UInt16) -> Bool {
            let advance = Int(total &- confirmed)
            guard advance > 0, advance <= unconfirmed else { return false }
            confirmed = total
            return true
        }
    }

    enum Incoming: Equatable, Sendable {
        case message(ChannelMessage)
        case raw(tag: UInt8, body: Data)
    }

    /// The receiving half of one session. Reassembles where records arrive,
    /// decodes on its own queue and bounds everything not yet delivered.
    final class Receiver<Output: Sendable>: Sendable {
        static var maxBacklog: Int { 256 }
        static var maxBacklogBytes: Int { 2 * 1024 * 1024 }

        /// Held until the consumer has taken the message.
        final class Ticket: Sendable {
            private let owner: Receiver
            private let bytes: Int
            private let open = Mutex(true)
            fileprivate init(_ owner: Receiver, _ bytes: Int) { self.owner = owner; self.bytes = bytes }
            var isCurrent: Bool { owner.state.withLock { !$0.closed } }
            func finish() {
                guard open.withLock({ defer { $0 = false }; return $0 }) else { return }
                owner.state.withLock { $0.waiting -= 1; $0.waitingBytes -= bytes }
            }
            deinit { finish() }
        }

        private struct State {
            var inbox = Reassembler()
            var allowance = Allowance.receiving
            var waiting = 0
            var waitingBytes = 0
            var closed = false
        }
        private let state = Mutex(State())
        private let queue = DispatchQueue(label: "LipSync.ScriptChannel", qos: .utility)
        private let prepare: @Sendable (Incoming) -> Output?
        private let deliver: @Sendable (Output, Ticket) -> Void

        init(prepare: @escaping @Sendable (Incoming) -> Output?,
             deliver: @escaping @Sendable (Output, Ticket) -> Void) {
            self.prepare = prepare
            self.deliver = deliver
        }

        var backlog: Int { state.withLock { $0.waiting } }

        func close() { state.withLock { $0.closed = true; $0.inbox = Reassembler() } }

        func receive(tag: UInt8, body: Data, now: Double = ScriptChannel.now) {
            guard carries(tag) else { return }
            let raw = tag != ScriptChannel.tag
            // Queue under the lock so concurrent callers keep their order.
            state.withLock { state in
                guard !state.closed else { return }
                for payload in raw ? [body] : state.inbox.receiveAll(body, now: now) {
                    guard state.waiting < Self.maxBacklog,
                          state.waitingBytes + payload.count <= Self.maxBacklogBytes,
                          state.allowance.take(payload.count, now: now) else { continue }
                    state.waiting += 1
                    state.waitingBytes += payload.count
                    let ticket = Ticket(self, payload.count)
                    queue.async { [self] in
                        guard ticket.isCurrent else { return ticket.finish() }
                        let incoming: Incoming? = raw ? .raw(tag: tag, body: payload)
                            : decode(payload).map(Incoming.message)
                        guard let incoming, let output = prepare(incoming) else { return ticket.finish() }
                        deliver(output, ticket)
                    }
                }
            }
        }
    }
}

extension ProtocolOffer {
    /// This offer with valid script features appended.
    func adding(scriptFeatures names: [String]) -> ProtocolOffer {
        var offer = self
        offer.features += ScriptChannel.features(names).filter { !features.contains($0) }
        return offer
    }
}
