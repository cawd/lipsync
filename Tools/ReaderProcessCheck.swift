// Compile with Shared/ReadingWire.swift, Mac/SelfImprovement.swift and Mac/ReaderProcess.swift.
// Uses only synthetic input over the same pipes as the Mac window.
import Foundation

@main struct ReaderProcessCheck {
    @MainActor static func main() async throws {
        let process = ReaderProcess()
        defer { process.cancel() }
        // Stop a cold start, then immediately replace it. Cleanup from the old
        // request must leave the next connection intact.
        let startup = Task { try await process.warmUp() }
        try await Task.sleep(for: .milliseconds(50))
        startup.cancel()
        process.cancel()
        try await process.warmUp()
        do { try await startup.value } catch is CancellationError {}
        // This exceeds a pipe buffer. A blocking read of a complete buffer
        // on the response side would stall on the short readiness message.
        let still = Data(repeating: 120, count: ReadingWire.cropBytes * 25)
        do {
            _ = try await process.transcribe(still.dropLast(), preview: true)
            preconditionFailure("Accepted a partial frame")
        } catch is LocalizedError {}
        for preview in [true, false] {
            let response = try await process.transcribe(still, preview: preview)
            precondition(response.isEmpty)
        }
        // As in Engine/test_runner.py, move a rectangle in the mouth window
        // to exercise inference past the motion gate. Ignore any invented words.
        var moving = still
        for frame in 0..<25 {
            let height = frame % 7 + 2
            let lips = frame * ReadingWire.cropBytes + ReadingWire.cropBytes / 2
            for row in (44 - height)..<(44 + height) {
                for col in 25..<63 { moving[lips + row * 88 + col] = 45 }
            }
        }
        for preview in [true, false] {
            let start = ContinuousClock.now
            _ = try await process.transcribe(moving, preview: preview)
            print(preview ? "Synthetic preview" : "Synthetic final", start.duration(to: .now))
        }
        let window = try await process.transcribeWindow(moving, learn: false)
        precondition(window.times?.count == window.text.split(whereSeparator: \.isWhitespace).count)
        process.cancel()
        let response = try await process.transcribe(still)
        precondition(response.isEmpty)
        print("Reader cancelled, restarted and rejected partial, preview and final static input.")
    }
}
