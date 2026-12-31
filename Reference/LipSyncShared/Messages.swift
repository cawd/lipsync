import Foundation

public enum SessionPhase: String, Codable, Sendable {
    case off, starting, ready, recording, decoding, failed
}

public struct SessionStatus: Codable, Sendable, Equatable {
    public let phase: SessionPhase
    public let updatedAt: Date
    public let message: String?
    public let requestID: UUID?
    public let includeContext: Bool
    /// Replaceable display text. Only a Transcript can authorize an insertion.
    public internal(set) var preview: String?

    public init(phase: SessionPhase, updatedAt: Date = Date(), message: String? = nil, requestID: UUID? = nil,
                includeContext: Bool = false, preview: String? = nil) {
        self.phase = phase
        self.updatedAt = updatedAt
        self.message = message
        self.requestID = requestID
        self.includeContext = includeContext
        if requestID != nil, phase == .recording || phase == .decoding, let preview {
            let line = preview.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            self.preview = line.isEmpty ? nil : String(line.suffix(1_000))
        }
    }

    /// A stopped host cannot invalidate its own heartbeat. Account for clock changes in either direction.
    public var isFresh: Bool { abs(updatedAt.timeIntervalSinceNow) < 6 }

    public func livePreview(for id: UUID) -> String? {
        guard isFresh, requestID == id, phase == .recording || phase == .decoding else { return nil }
        return preview
    }
}

public enum CommandKind: String, Codable, Sendable {
    case begin, finish, cancel, stop
}

public struct CaptureCommand: Codable, Sendable, Equatable {
    public let kind: CommandKind
    public let requestID: UUID
    public let context: String
    public let createdAt: Date

    public init(kind: CommandKind, requestID: UUID, context: String = "", createdAt: Date = Date()) {
        self.kind = kind
        self.requestID = requestID
        self.context = kind == .begin ? String(context.suffix(240)) : ""
        self.createdAt = createdAt
    }
}

public struct Transcript: Codable, Sendable, Equatable {
    public let requestID: UUID
    public let text: String
    public let alternatives: [String]
    public let error: String?
    public let createdAt: Date

    public init(requestID: UUID, text: String, alternatives: [String] = [], error: String? = nil,
                createdAt: Date = Date()) {
        self.requestID = requestID
        self.text = text
        self.alternatives = Array(alternatives.prefix(2))
        self.error = error
        self.createdAt = createdAt
    }
}
