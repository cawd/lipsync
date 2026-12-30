import CryptoKit
import Foundation

struct LearningIndicator: Sendable, Equatable {
    let title: String
    let detail: String
    let badge: String
    let running: Bool
    let retry: Bool

    static let starting = progress("Preparing saved corrections", badge: "Training")
    static let loading = progress("Loading the selected model", badge: "Saving")

    static func paused(_ detail: String) -> Self {
        Self(title: "Learning paused", detail: detail, badge: "Paused", running: false, retry: true)
    }

    static func progress(_ message: String, badge: String? = nil) -> Self {
        let pass = Array(message.split(separator: " ").suffix(4))
        let label: String
        if let badge {
            label = badge
        } else if pass.count == 4, pass[0] == "Pass", pass[2] == "of",
                  let index = Int(pass[1]), let total = Int(pass[3]), index > 0, index <= total {
            label = "Pass \(index)/\(total)"
        } else if message.hasPrefix("Comparing") || message.hasPrefix("Checking") {
            label = "Checking"
        } else if message.hasPrefix("Installing") {
            label = "Saving"
        } else {
            label = "Training"
        }
        return Self(title: "Learning on this Mac", detail: message, badge: label, running: true, retry: false)
    }
}

/// Only explicit confirmations and corrections cross this boundary. The background
/// worker gets a private folder, never command-line arguments containing text.
struct LearningStore: Sendable {
    static let home = URL.applicationSupportDirectory.appendingPathComponent("LipSync/Learning", isDirectory: true)
    let root: URL
    init(root: URL = Self.home) { self.root = root }
    var pending: URL { root.appendingPathComponent("pending", isDirectory: true) }
    var projection: URL { root.appendingPathComponent("projection.bin") }

    struct Status: Decodable, Equatable, Sendable {
        let state: String
        let message: String
        struct Score: Decodable, Equatable, Sendable {
            let words, stock, candidate, active: Int
            let selected: String
        }
        let result: Score?

        var indicator: LearningIndicator {
            switch state {
            case "learning": return .progress(message)
            case "waiting":
                return LearningIndicator(title: "Waiting to train", detail: message, badge: "Waiting",
                                         running: false, retry: message.contains("calibration"))
            case "failed": return .paused(message)
            case "ready":
                guard let result, result.words > 0, result.active >= 0,
                      ["new", "stock", "previous"].contains(result.selected) else {
                    return .paused("The trainer returned an incomplete score. Try again.")
                }
                let updated = result.selected == "new"
                let title = updated ? "Personal model updated" :
                    (result.selected == "stock" ? "Kept the stock model" : "Kept your previous model")
                let errors = result.active == 1 ? "1 word error" : "\(result.active) word errors"
                let comparison = updated ? "Stock had \(result.stock)." : "The candidate had \(result.candidate)."
                var detail = "\(errors) across \(result.words) held-out words. \(comparison)"
                if message.contains("could not be read") { detail += " Some clips were unreadable." }
                return LearningIndicator(title: title, detail: detail, badge: updated ? "Updated" : "Kept best",
                                         running: false, retry: false)
            default: return .paused("The trainer returned an unknown status. Try again.")
            }
        }
    }

    var status: Status? {
        try? JSONDecoder().decode(Status.self, from: Data(contentsOf: root.appendingPathComponent("status.json")))
    }

    var needsRun: Bool {
        let jobs = try? FileManager.default.contentsOfDirectory(atPath: pending.path)
        if jobs?.contains(where: { UUID(uuidString: $0) != nil }) == true { return true }
        let state = status?.state
        if state == "waiting" || state == "failed" { return false }
        return state == "learning" || FileManager.default.fileExists(atPath: root.appendingPathComponent(".needs-training").path)
    }

    func save(clip: MouthClip, original: String, phrase: String, confirmed: Bool = false,
              sessionID: UUID = UUID(), createdAt: Date = Date()) throws {
        try clip.validate()
        guard !confirmed || original == phrase, !original.isEmpty, original.count <= 240, !phrase.isEmpty, phrase.count <= 240,
              phrase.contains(where: { $0.isLetter || $0.isNumber }) else {
            throw DecodeError.server("Use a phrase of 1–240 characters.")
        }
        let fm = FileManager.default
        let id = UUID().uuidString
        let staging = root.appendingPathComponent("." + id, isDirectory: true)
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: pending, withIntermediateDirectories: true, attributes: permissions)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: permissions)
        defer { try? fm.removeItem(at: staging) }
        let frames = clip.frames.reduce(into: Data()) { $0.append($1) }
        let digest = SHA256.hash(data: frames).map { String(format: "%02x", $0) }.joined()
        let metadata = try JSONEncoder().encode([
            "original": original, "phrase": phrase, "clip": digest,
            "kind": confirmed ? "confirmed" : "corrected", "sessionID": sessionID.uuidString,
            "createdAt": ISO8601DateFormatter().string(from: createdAt), "mode": "silent"
        ])
        try metadata.write(to: staging.appendingPathComponent("metadata.json"), options: .atomic)
        try frames.write(to: staging.appendingPathComponent("frames.gray"), options: .atomic)
        try fm.moveItem(at: staging, to: pending.appendingPathComponent(id))
    }

    func run(trainer: String? = Bundle.main.object(forInfoDictionaryKey: "LipSyncTrainer") as? String,
             optimize: Bool = false, progress: @escaping @MainActor @Sendable (LearningIndicator) -> Void) async throws -> Status {
        guard let path = trainer, FileManager.default.isExecutableFile(atPath: path) else {
            throw DecodeError.server("Correction saved. Rebuild from the original checkout to resume training.")
        }
        let baseline = status
        let monitor = Task.detached(priority: .utility) {
            var last = baseline
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(350))
                guard let current = status, current != last else { continue }
                last = current
                // Only stdout from this invocation can report its final outcome.
                if current.state == "learning" { await progress(current.indicator) }
            }
        }
        defer { monitor.cancel() }
        return try await withCheckedThrowingContinuation { completion in
            // Drain the single JSON report while the process runs. Never forward
            // stderr or use an earlier successful status file on a launch failure.
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: path)
                if optimize { process.arguments = ["--optimize"] }
                process.qualityOfService = .utility
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    completion.resume(returning: try Self.report(data, exitCode: process.terminationStatus))
                } catch {
                    completion.resume(throwing: error)
                }
            }
        }
    }

    static func report(_ data: Data, exitCode: Int32) throws -> Status {
        let status = try? JSONDecoder().decode(Status.self, from: data)
        if let status, status.state == "failed" { throw DecodeError.server(status.message) }
        guard exitCode == 0, let status, ["waiting", "ready"].contains(status.state) else {
            throw DecodeError.server("Training didn’t finish. Check the local training environment and retry.")
        }
        return status
    }
}
