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
}

/// A private stdio channel. The Python process never opens a listening socket.
private final class Worker: Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init() throws {
        let env = ProcessInfo.processInfo.environment
        // Local development build. No implicit search of cwd or PATH for executable code.
        let folder = env["LIPSYNC_ENGINE"].map { URL(fileURLWithPath: $0) }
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

    func cancel() {
        worker?.stop()
        worker = nil
        busy = false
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
        guard worker == nil else { return }
        let child = try Worker()
        worker = child
        guard try await exchange(child).ready == true else {
            cancel()
            throw ReaderFailure("The local reader did not start.")
        }
    }

    func transcribe(_ frames: Data, preview: Bool = false) async throws -> String {
        try Task.checkCancellation()
        let size = ReadingWire.cropBytes
        let count = frames.count / size
        guard (10...200).contains(count), frames.count == count * size else {
            throw ReaderFailure("Capture a complete phrase and try again.")
        }
        if worker == nil { try await warmUp() }
        guard let child = worker else { throw CancellationError() }
        let header: [String: Any] = ["frames": count, "preview": preview]
        var request = try JSONSerialization.data(withJSONObject: header)
        request.append(10)
        request.append(frames)
        guard let text = try await exchange(child, request: request).text else {
            throw ReaderFailure("No reply from the local reader.")
        }
        return text
    }
}
