import CryptoKit
import Foundation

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
}

/// Framing and authenticated transport for paired visual-reading sessions.
/// USB can still transport the original LSF1 frames separately.
enum ReadingWire {
    static let headerSize = 8
    static let cropWidth = 88
    static let cropBytes = cropWidth * cropWidth * 2
    static let maxCaptionBytes = 4096
    /// A longer gap between samples, or a new track, starts a separate run.
    static let maxSampleGap = 0.09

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
        private let privateKey = Curve25519.KeyAgreement.PrivateKey()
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

        init(role: ReadingRole) { self.role = role }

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

        func hello(studyMode: Bool = false, dual: Bool = false) -> Data {
            let requested: Mode = studyMode ? .study : (dual ? .liveDual : .live)
            guard !sentHello, mode == nil || mode == requested else { return Data() }
            mode = requested
            sentHello = true
            var payload = Data([1, 0, requested.rawValue])
            payload.append(privateKey.publicKey.rawRepresentation)
            return frameHandshake(payload)
        }

        func confirmPairing() throws {
            guard sentHello, sendKey != nil, receiveKey != nil else { throw WireError.notPaired }
            isConfirmed = true
        }

        func packet(_ message: ReadingMessage) throws -> Data {
            guard isConfirmed, let key = sendKey else { throw WireError.notPaired }
            try validateOutgoing(message)
            let plaintext = try encodeMessage(message)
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
                let local = privateKey.publicKey.rawRepresentation
                let remote = publicKey.rawRepresentation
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
            let message = try decodeMessage(plaintext)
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
                continuousHold = nil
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
                guard role == .phone, captions, incomingHold == id, continuousHold == nil,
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
                      data.count == sampleBytes(study: mode == .study, dual: dual) else { throw WireError.badPayload }
                let expected = outgoingSample[id, default: 0]
                guard sequence == expected else { throw WireError.sequenceGap }
                outgoingSample[id] = expected &+ 1
            case let .end(id), let .reject(id):
                guard role == .phone, incomingHold == id else { throw WireError.badHold }
                incomingHold = nil
                lastClosedIncomingHold = id
                outgoingSample[id] = nil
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
                continuousHold = nil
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
                guard role == .mac, captions, outgoingHold == id, continuousHold == nil,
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
                      data.count == sampleBytes(study: mode == .study, dual: dual) else { throw WireError.badPayload }
                let expected = expectedSample[id, default: 0]
                guard sequence == expected else { throw WireError.sequenceGap }
                expectedSample[id] = expected &+ 1
            case let .end(id), let .reject(id):
                guard role == .mac, outgoingHold == id else { throw WireError.badHold }
                outgoingHold = nil
                lastClosedOutgoingHold = id
                expectedSample[id] = nil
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
            guard timestamp.isFinite, timestamp >= 0, [cropBytes, sampleBytes(study: true)].contains(cropPair.count) else { throw WireError.badPayload }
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
        }
        return data
    }

    private static func decodeMessage(_ data: Data) throws -> ReadingMessage {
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
            guard timestamp.isFinite, timestamp >= 0, [cropBytes, sampleBytes(study: true)].contains(data.count - offset) else { throw WireError.badPayload }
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
        default: throw WireError.badPayload
        }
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
