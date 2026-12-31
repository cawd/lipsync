import Foundation

/// A separate local corpus. Never enumerate this directory from the correction
/// worker, the vocabulary builder or VisualMemory, including during evaluation.
struct PracticeStore: Sendable {
    static let shortSession = 16
    static let sizes = [71, 71, 40, 40]
    let root: URL
    let sessions: [[String]]

    init(root: URL = URL.applicationSupportDirectory.appendingPathComponent("LipSync/Practice-v1"),
         file: URL? = Bundle.main.url(forResource: "PracticePrompts", withExtension: "txt")) throws {
        guard let file else { throw DecodeError.modelUnavailable }
        let text = try String(contentsOf: file, encoding: .utf8)
        let prompts = text.components(separatedBy: "\n\n").map { $0.split(separator: "\n").map(String.init) }
        guard prompts.map(\.count) == Self.sizes, Set(prompts.flatMap { $0 }).count == 222 else {
            throw DecodeError.invalidResponse
        }
        sessions = prompts
        self.root = root
    }

    func folder(_ session: Int) -> URL { root.appendingPathComponent("session-\(session + 1)") }

    func completed(_ session: Int) -> Int {
        let entries = Set((try? FileManager.default.contentsOfDirectory(atPath: folder(session).path)) ?? [])
        return sessions[session].indices.prefix { entries.contains("take-\($0)") }.count
    }

    struct Sample: Encodable {
        let seconds: Double
        let landmarks: MouthCropper.WideFrame.Landmarks
    }

    struct Metadata: Encodable {
        let session, index: Int
        let phrase, split: String
        let mode = "silent"
        let recorded: Date
        let accepted: Bool
        let issue: String?
        let limitedRange: Bool
        let observations: [Sample]
    }

    func save(_ attempt: MacCamera.Attempt, session: Int, index: Int) throws {
        let fm = FileManager.default
        let parent = folder(session)
        let id = UUID().uuidString
        let stage = parent.appendingPathComponent("." + id)
        let perms: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: perms)
        var directory = root
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: perms)
        defer { try? fm.removeItem(at: stage) }
        let valid = attempt.clip != nil && attempt.issue == nil
        let metadata = Metadata(session: session + 1, index: index, phrase: sessions[session][index],
            split: session < 2 ? "train" : "evaluation", recorded: Date(), accepted: valid,
            issue: attempt.issue, limitedRange: attempt.limitedRange,
            observations: attempt.observations.map { Sample(seconds: $0.time, landmarks: $0.frame.landmarks) })
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: stage.appendingPathComponent("metadata.json"))
        let wide = attempt.observations.reduce(into: Data()) { $0.append($1.frame.pixels) }
        try wide.write(to: stage.appendingPathComponent("wide.gray"))
        if let clip = attempt.clip {
            try clip.validate()
            guard !wide.isEmpty else { throw DecodeError.invalidFrames }
            let native = clip.frames.reduce(into: Data()) { $0.append($1) }
            try native.write(to: stage.appendingPathComponent("native.gray"))
        }
        let name = valid ? "take-\(index)" : "miss-\(id)"
        try fm.moveItem(at: stage, to: parent.appendingPathComponent(name))
    }

    func setAside(session: Int, index: Int) throws {
        let parent = folder(session)
        try FileManager.default.moveItem(at: parent.appendingPathComponent("take-\(index)"),
            to: parent.appendingPathComponent("retired-" + UUID().uuidString))
    }
}
