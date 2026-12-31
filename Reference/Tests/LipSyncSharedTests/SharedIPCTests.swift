import Foundation
import Testing
@testable import LipSyncShared

final class SharedIPCTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func clients() throws -> (app: SharedIPC, keyboard: SharedIPC) {
        try (SharedIPC(directory: directory), SharedIPC(directory: directory))
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    @Test func warmSessionAndHeartbeatExpiry() throws {
        let (app, keyboard) = try clients()
        #expect(try keyboard.status() == nil)
        let status = SessionStatus(phase: .recording, message: "Recording", requestID: UUID())
        try app.publish(status)
        #expect(try keyboard.status() == status)
        #expect(try keyboard.status()?.isFresh == true)
        #expect(try keyboard.status()?.includeContext == false)
        try app.publish(SessionStatus(phase: .ready, includeContext: true))
        #expect(try keyboard.status()?.includeContext == true)
        try app.publish(SessionStatus(phase: .ready, updatedAt: Date().addingTimeInterval(-7)))
        #expect(try keyboard.status()?.isFresh == false)
    }

    @Test func draftsReplaceEachOtherAndNeverBecomeTranscripts() throws {
        let (app, keyboard) = try clients()
        let id = UUID()
        try app.publish(SessionStatus(phase: .recording, requestID: id, preview: "Meet"))
        #expect(try keyboard.status()?.livePreview(for: id) == "Meet")
        #expect(try keyboard.status()?.livePreview(for: UUID()) == nil)
        try app.publish(SessionStatus(phase: .recording, requestID: id, preview: "Meet me"))
        #expect(try keyboard.status()?.livePreview(for: id) == "Meet me")
        try keyboard.send(.init(kind: .finish, requestID: id))
        try app.publish(SessionStatus(phase: .decoding, requestID: id, preview: "Meet\nme there"))
        #expect(try keyboard.status()?.livePreview(for: id) == "Meet me there")
        #expect(try keyboard.takeTranscript(for: id) == nil)
        try app.publish(Transcript(requestID: id, text: "Meet me there."))
        #expect(try keyboard.status()?.preview == nil)
        #expect(try keyboard.takeTranscript(for: id)?.text == "Meet me there.")
    }

    @Test func cancelStopAndNewRequestsImmediatelyDiscardDrafts() throws {
        let (app, keyboard) = try clients()
        let id = UUID()
        let recording = SessionStatus(phase: .recording, requestID: id, preview: "Draft")
        try app.publish(recording)
        try keyboard.send(.init(kind: .cancel, requestID: UUID()))
        #expect(try keyboard.status()?.preview == "Draft")
        for command in [CaptureCommand(kind: .cancel, requestID: id),
                        CaptureCommand(kind: .stop, requestID: UUID()),
                        CaptureCommand(kind: .begin, requestID: UUID())] {
            try app.publish(recording)
            try keyboard.send(command)
            #expect(try keyboard.status()?.preview == nil)
        }
    }

    @Test func previewsRequireAnActiveFreshRequest() throws {
        let id = UUID()
        for phase in [SessionPhase.off, .starting, .ready, .failed] {
            #expect(SessionStatus(phase: phase, requestID: id, preview: "Draft").preview == nil)
        }
        #expect(SessionStatus(phase: .recording, preview: "No request").preview == nil)
        #expect(SessionStatus(phase: .recording, requestID: id, preview: "   ").preview == nil)
        let stale = SessionStatus(phase: .recording, updatedAt: Date().addingTimeInterval(-7),
                                  requestID: id, preview: "Draft")
        #expect(stale.livePreview(for: id) == nil)

        let legacy = Data(#"{"phase":"ready","updatedAt":0,"includeContext":false}"#.utf8)
        #expect(try JSONDecoder().decode(SessionStatus.self, from: legacy).preview == nil)
    }

    @Test func commandsSurviveCoalescedNotificationsInOrder() throws {
        let (app, keyboard) = try clients()
        let request = UUID()
        let context = String(repeating: "👋🏽", count: 240)
        let begin = CaptureCommand(kind: .begin, requestID: request, context: "ignore" + context)
        let finish = CaptureCommand(kind: .finish, requestID: request, context: "ignore")
        try keyboard.send(begin)
        try app.publish(SessionStatus(phase: .ready))
        try keyboard.send(finish)
        let commands = try app.drainCommands()
        #expect(commands == [begin, finish])
        #expect(commands.first?.context == context)
        #expect(commands.last?.context == "")
        #expect(try app.drainCommands().isEmpty)
    }

    @Test func oldAndExcessCommandsDropped() throws {
        let (app, keyboard) = try clients()
        let old = CaptureCommand(kind: .begin, requestID: UUID(), createdAt: Date().addingTimeInterval(-11))
        try keyboard.send(old)
        #expect(try app.drainCommands().isEmpty)
        let commands = (0..<35).map { _ in CaptureCommand(kind: .cancel, requestID: UUID()) }
        for command in commands { try keyboard.send(command) }
        #expect(try app.drainCommands() == Array(commands.suffix(32)))
    }

    @Test func transcriptConsumedOnceByMatchingRequest() throws {
        let (app, keyboard) = try clients()
        let first = Transcript(requestID: UUID(), text: "moon", alternatives: ["pool", "boom", "blue"])
        let second = Transcript(requestID: UUID(), text: "", error: "No face detected")
        try app.publish(first)
        try app.publish(second)
        #expect(try keyboard.takeTranscript(for: UUID()) == nil)
        #expect(try keyboard.takeTranscript(for: second.requestID) == second)
        #expect(try keyboard.takeTranscript(for: first.requestID)?.alternatives == ["pool", "boom"])
        #expect(try keyboard.takeTranscript(for: first.requestID) == nil)
    }

    @Test func transcriptReplacementAndExpiry() throws {
        let (app, keyboard) = try clients()
        let id = UUID()
        try app.publish(Transcript(requestID: id, text: "old"))
        try app.publish(Transcript(requestID: id, text: "new"))
        #expect(try keyboard.takeTranscript(for: id)?.text == "new")
        #expect(try keyboard.takeTranscript(for: id) == nil)
        try app.publish(Transcript(requestID: id, text: "expired", createdAt: Date().addingTimeInterval(-61)))
        #expect(try keyboard.takeTranscript(for: id) == nil)
    }

    @Test func concurrentHeartbeatsAndCommandsDoNotOverwriteEachOther() throws {
        let (app, keyboard) = try clients()
        let commands = (0..<24).map { _ in CaptureCommand(kind: .begin, requestID: UUID()) }
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            for command in commands {
                do {
                    if index == 0 { try app.publish(SessionStatus(phase: .ready)) }
                    else { try keyboard.send(command) }
                } catch {
                    Issue.record(error)
                }
            }
        }
        #expect(try app.drainCommands() == commands)
        #expect(try keyboard.status()?.phase == .ready)
    }

    @MainActor @Test func darwinWakeupDeliveredOnMainThread() async throws {
        let (app, keyboard) = try clients()
        var notified = false
        let observer = keyboard.observe {
            #expect(Thread.isMainThread)
            notified = true
        }
        defer { withExtendedLifetime(observer) {} }
        try app.publish(SessionStatus(phase: .ready))
        let deadline = ContinuousClock.now + .seconds(2)
        while !notified && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(notified)
    }
}
