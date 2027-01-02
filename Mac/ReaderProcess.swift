import Foundation
import Darwin

private struct ReaderFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private struct ReaderReply: Decodable, Sendable {
    let ready: Bool?
    let text: String?
    let error: String?
    let confidence: Double?
    let low: Bool?
    let reading: String?
    let ok: Bool?
    let learned: Int?
    let entries: [CorrectionRecord]?
    let total: Int?
    let next: Int?
    let times: [Double]?

    private enum CodingKeys: String, CodingKey {
        case ready, text, error, confidence, low, reading, ok, learned, entries, total, next, times
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ready = try values.decodeIfPresent(Bool.self, forKey: .ready)
        text = try values.decodeIfPresent(String.self, forKey: .text)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        // Optional learning fields must never cost the user a phrase.
        confidence = try? values.decodeIfPresent(Double.self, forKey: .confidence)
        low = try? values.decodeIfPresent(Bool.self, forKey: .low)
        reading = try? values.decodeIfPresent(String.self, forKey: .reading)
        ok = try? values.decodeIfPresent(Bool.self, forKey: .ok)
        learned = try? values.decodeIfPresent(Int.self, forKey: .learned)
        entries = try? values.decodeIfPresent([CorrectionRecord].self, forKey: .entries)
        total = try? values.decodeIfPresent(Int.self, forKey: .total)
        next = try? values.decodeIfPresent(Int.self, forKey: .next)
        times = try? values.decodeIfPresent([Double].self, forKey: .times)
    }
}

/// The signed engine inside packaged builds. Plain Xcode builds have none.
enum BundledEngine {
    private static func info(_ key: String) -> String? {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
    static let channel = info("LipSyncChannel")
    static let folder: URL? = {
        guard channel != nil, let url = Bundle.main.resourceURL?.appendingPathComponent("Engine"),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("runner.py").path)
        else { return nil }
        return url
    }()
    static var isBundled: Bool { folder != nil }
    static var python: URL? { folder?.appendingPathComponent(".venv/bin/python") }
    /// Weights live outside the read-only bundle and are shared by both channels.
    static let models: URL = {
        let override = channel == "release" ? nil
            : ProcessInfo.processInfo.environment["LIPSYNC_MODELS"] ?? info("LipSyncDevModels")
        return override.map { URL(fileURLWithPath: $0) }
            ?? URL.applicationSupportDirectory.appending(path: "LipSync/Models")
    }()
    static var corrections: URL? {
        // Pull request previews pair on the release channel but keep their own data.
        if Bundle.main.bundleIdentifier?.hasSuffix(".preview") == true {
            return URL.applicationSupportDirectory.appending(path: "LipSync Preview/Corrections.json")
        }
        return channel == "lab"
            ? URL.applicationSupportDirectory.appending(path: "LipSync Lab/Corrections.json") : nil
    }

    static func resolve(_ override: String?) -> URL? {
        if channel == "release" { return folder }
        return override.map { URL(fileURLWithPath: $0) } ?? folder
    }

    /// `-B` keeps Python from writing into the signed bundle.
    static func arguments(_ arguments: [String], folder: URL, corrections: URL?) -> [String] {
        var result = arguments
        if corrections == nil, let store = Self.corrections { result += ["--corrections", store.path] }
        guard isBundled, folder == Self.folder else { return result }
        result.insert("-B", at: 0)
        if !result.contains("--models") { result += ["--models", models.path] }
        return result
    }
}

/// A private stdio channel. The Python process never opens a listening socket.
private final class Worker: Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    let memoryOnly: Bool

    init(corrections: URL? = nil, memoryOnly: Bool = false) throws {
        self.memoryOnly = memoryOnly
        let env = ProcessInfo.processInfo.environment
        // Local development build. No implicit search of cwd or PATH for executable code.
        let folder = BundledEngine.resolve(env["LIPSYNC_ENGINE"])
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Engine")
        let python = folder.appendingPathComponent(".venv/bin/python")
        let script = folder.appendingPathComponent("runner.py")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: script.path) else {
            throw ReaderFailure("Run the reader setup in the LipSync project first.")
        }
        process.executableURL = python
        process.arguments = ["-E", "-s", "-u", script.path]
        if let corrections { process.arguments! += ["--corrections", corrections.path] }
        if memoryOnly { process.arguments!.append("--memory-only") }
        process.arguments = BundledEngine.arguments(process.arguments!, folder: folder, corrections: corrections)
        process.currentDirectoryURL = folder
        process.environment = [
            "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": NSTemporaryDirectory(), "HF_HUB_OFFLINE": "1",
            "TRANSFORMERS_OFFLINE": "1", "TOKENIZERS_PARALLELISM": "false"
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }

    /// One outstanding command. Read and write off the UI and USB queues.
    func exchange(_ request: Data?) throws -> ReaderReply {
        if let request {
            try input.fileHandleForWriting.write(contentsOf: request)
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 16384 {
            // FileHandle.read(upToCount:) can wait to fill the whole buffer
            // on a live pipe even after the newline is available.
            let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, 4096)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
            if data.last == 10 {
                let result = try JSONDecoder().decode(ReaderReply.self, from: data)
                if let message = result.error { throw ReaderFailure(message) }
                return result
            }
        }
        throw ReaderFailure("Reader stopped. Check the local models and try again.")
    }
}

@MainActor
final class ReaderProcess {
    private var worker: Worker?
    private var busy = false
    private let store: URL?
    // Every command waits its turn on the single pipe, in arrival order.
    private var occupied = false
    private var waiting = [CheckedContinuation<Void, Never>]()
    // Reading IDs belong to the worker that issued them.
    private var issued = [String]()
    private var unsentFeedback = 0
    private var generation = 0
    // A retired worker finishing its feedback, unless a new session adopts it.
    private var retiring = false
    private var ready = false
    // A session's cold start. Readings wait for it instead of failing.
    private var coldStart: (id: UUID, done: Task<Void, Never>)?

    init(corrections: URL? = nil) { store = corrections }

    func cancel() {
        worker?.stop()
        worker = nil
        busy = false
        retiring = false
        ready = false
        coldStart = nil
        issued = []
        generation += 1
    }

    /// End a session without dropping feedback the user already gave.
    func retire() {
        guard unsentFeedback > 0, let child = worker else { return cancel() }
        let current = generation
        retiring = true
        Task {
            await acquire()
            defer { release() }
            if worker === child, generation == current, retiring { cancel() }
        }
    }

    private func acquire() async {
        if occupied {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            occupied = true
        }
    }

    private func release() {
        if waiting.isEmpty { occupied = false } else { waiting.removeFirst().resume() }
    }

    private func exchange(_ child: Worker, request: Data? = nil) async throws -> ReaderReply {
        guard !busy else { throw ReaderFailure("Wait for the current phrase.") }
        busy = true
        let timeout = Task {
            try await Task.sleep(for: .seconds(90))
            if !Task.isCancelled, self.worker === child { child.stop() }
        }
        defer {
            timeout.cancel()
            if worker === child { busy = false }
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) { try child.exchange(request) }.value
            } onCancel: {
                child.stop()
            }
            try Task.checkCancellation()
            guard worker === child else { throw CancellationError() }
            return result
        } catch {
            // A previous connection's failure must never reset a new worker.
            guard worker === child else { throw CancellationError() }
            cancel()
            try Task.checkCancellation()
            throw error
        }
    }

    func warmUp() async throws {
        try Task.checkCancellation()
        retiring = false
        guard worker == nil else { return }
        let (signal, finish) = AsyncStream<Void>.makeStream()
        let id = UUID()
        coldStart = (id, Task { for await _ in signal {} })
        defer {
            if coldStart?.id == id { coldStart = nil }
            finish.finish()
        }
        let child = try Worker(corrections: store)
        worker = child
        guard try await exchange(child).ready == true else {
            cancel()
            throw ReaderFailure("The local reader did not start.")
        }
        ready = true
    }

    private func request(_ frames: Data, preview: Bool, learn: Bool = false, timed: Bool = false) throws -> Data {
        let size = ReadingWire.cropBytes
        let count = frames.count / size
        guard (10...320).contains(count), frames.count == count * size else {
            throw ReaderFailure("Capture a complete phrase and try again.")
        }
        var header: [String: Any] = ["frames": count, "preview": preview]
        if learn { header["learn"] = true }
        if timed { header["timed"] = true }
        var request = try JSONSerialization.data(withJSONObject: header)
        request.append(10)
        request.append(frames)
        return request
    }

    private func read(_ frames: Data, preview: Bool, learn: Bool,
                      timed: Bool = false) async throws -> (String, ReaderReply) {
        try Task.checkCancellation()
        let request = try request(frames, preview: preview, learn: learn, timed: timed)
        // Leftover video may ask while a reconnect restarts the reader.
        while let loading = coldStart {
            await loading.done.value
            try Task.checkCancellation()
        }
        if worker == nil || retiring { try await warmUp() }
        let current = generation
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard let child = worker, generation == current else { throw CancellationError() }
        let reply = try await exchange(child, request: request)
        guard let text = reply.text else {
            throw ReaderFailure("No reply from the local reader.")
        }
        return (text, reply)
    }

    func transcribe(_ frames: Data, preview: Bool = false) async throws -> String {
        try await read(frames, preview: preview, learn: false).0
    }

    /// A final reading that applies saved corrections and reports confidence.
    func transcribeLearning(_ frames: Data) async throws -> ScoredReading {
        let (text, reply) = try await read(frames, preview: false, learn: true)
        return scored(text, reply)
    }

    /// One window of a long reading, with the frame at which each word falls.
    func transcribeWindow(_ frames: Data, learn: Bool) async throws -> ScoredReading {
        let (text, reply) = try await read(frames, preview: false, learn: learn, timed: true)
        var reading = learn ? scored(text, reply) : ScoredReading(text: text)
        reading.times = reply.times
        return reading
    }

    private func scored(_ text: String, _ reply: ReaderReply) -> ScoredReading {
        guard let id = reply.reading, ReviewLimits.validID(id),
              let confidence = reply.confidence, confidence.isFinite, let low = reply.low else {
            return ScoredReading(text: text)
        }
        issued.append(id)
        if issued.count > 32 { issued.removeFirst(issued.count - 32) }
        return ScoredReading(text: text, confidence: min(max(confidence, 0), 1), low: low, reading: id)
    }

    private func command(_ header: [String: Any], body: Data = Data()) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: header)
        data.append(10)
        guard data.count <= 512 else { throw ReaderFailure("That correction request is too long.") }
        data.append(body)
        return data
    }

    /// Takes its place in the queue before returning, so the next reading
    /// already benefits. The result is the number of learned entries, or nil.
    @discardableResult
    func learn(_ feedback: ReadingFeedback, readings: [String], kept: [[Int]] = []) -> Task<Int?, Never> {
        let body: Data
        let kind: String
        switch feedback {
        case .confirm: (kind, body) = ("confirm", Data())
        case .correct(let text): (kind, body) = ("correct", Data(text.utf8))
        }
        var header: [String: Any] = ["feedback": kind, "readings": readings, "bytes": body.count]
        if !kept.isEmpty { header["kept"] = kept }
        guard worker != nil, (1...ReviewLimits.maxReadings).contains(readings.count),
              kept.isEmpty || kept.count == readings.count,
              readings.allSatisfy(issued.contains), body.count <= ReviewLimits.maxBytes,
              feedback == .confirm || !body.isEmpty,
              let request = try? command(header, body: body) else { return Task { nil } }
        let current = generation
        unsentFeedback += 1
        // Claim the pipe now when it is free. Otherwise join the line.
        let claimed = !occupied
        if claimed { occupied = true }
        return Task {
            defer { unsentFeedback -= 1 }
            if !claimed { await acquire() }
            defer { release() }
            guard let child = worker, generation == current,
                  let reply = try? await exchange(child, request: request), reply.ok == true else { return nil }
            return reply.learned ?? 0
        }
    }

    /// Runs `body` with exclusive use of the store. A loaded reader answers
    /// from its own copy. Otherwise a short-lived helper opens the store
    /// without loading the models.
    private func manage<T>(_ body: (Worker) async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        if let child = worker, ready { return try await body(child) }
        // A reader still loading opens the store only for its first command,
        // which waits in this queue.
        let helper = try Worker(corrections: store, memoryOnly: true)
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            helper.stop()
        }
        defer {
            timeout.cancel()
            helper.stop()
        }
        guard try await ask(helper, nil).ready == true else { throw ReaderFailure("Couldn’t open corrections.") }
        return try await body(helper)
    }

    private func ask(_ child: Worker, _ header: [String: Any]?) async throws -> ReaderReply {
        let request = try header.map { try command($0) }
        guard child.memoryOnly else {
            guard child === worker else { throw CancellationError() }
            return try await exchange(child, request: request)
        }
        return try await Task.detached(priority: .userInitiated) { try child.exchange(request) }.value
    }

    private func list(_ child: Worker) async throws -> [CorrectionRecord] {
        var entries = [CorrectionRecord]()
        while true {
            let reply = try await ask(child, ["memory": "list", "offset": entries.count])
            guard let page = reply.entries else { throw ReaderFailure("Couldn’t load corrections.") }
            entries += page
            guard let next = reply.next else {
                guard (reply.total ?? entries.count) == entries.count else {
                    throw ReaderFailure("Couldn’t load corrections.")
                }
                return entries
            }
            guard !page.isEmpty, next == entries.count else { throw ReaderFailure("Couldn’t load corrections.") }
        }
    }

    /// Every saved correction, newest first.
    func corrections() async throws -> [CorrectionRecord] {
        try await manage { try await list($0) }
    }

    func removeCorrection(_ id: String) async throws {
        try await manage { child in
            switch try await ask(child, ["memory": "remove", "id": id]).ok {
            case true?: return
            case false?:
                // The engine also answers false for an entry that is already gone.
                if try await list(child).contains(where: { $0.id == id }) {
                    throw ReaderFailure("Couldn’t remove that correction.")
                }
            case nil: throw ReaderFailure("Couldn’t remove that correction.")
            }
        }
    }

    func clearCorrections() async throws {
        guard try await manage({ try await ask($0, ["memory": "clear"]).ok }) == true else {
            throw ReaderFailure("Couldn’t clear corrections.")
        }
    }
}
