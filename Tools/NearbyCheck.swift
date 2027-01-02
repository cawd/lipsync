// Build with sh Tools/test-nearby.sh. The production phone and Mac transports
// talk to each other over loopback. No camera, user pairing, or model is used.
#if LIPSYNC_LOOPBACK_TEST
import Foundation
import simd
import Synchronization

@MainActor final class ReaderProcess {
    static var loads = 0
    static var waitForWarmUp = true
    private var loaded = false
    func cancel() { loaded = false }
    func retire() { cancel() }
    func transcribeLearning(_ clip: Data) async throws -> ScoredReading { fatalError("Self improvement is off") }
    func transcribeWindow(_ clip: Data, learn: Bool) async throws -> ScoredReading {
        ScoredReading(text: try await transcribe(clip, preview: false))
    }
    func learn(_ feedback: ReadingFeedback, readings: [String], kept: [[Int]] = []) -> Task<Int?, Never> { fatalError() }
    func corrections() async throws -> [CorrectionRecord] { fatalError() }
    func removeCorrection(_ id: String) async throws { fatalError() }
    func clearCorrections() async throws { fatalError() }
    func warmUp() async throws {
        while Self.waitForWarmUp { try await Task.sleep(for: .milliseconds(10)) }
        if !loaded { Self.loads += 1 }
        loaded = true
    }
    func transcribe(_ frames: Data, preview: Bool) async throws -> String {
        precondition(loaded && frames.count >= 10 * ReadingWire.cropBytes)
        return preview ? "Draft" : "Finished"
    }
}

@main enum NearbyCheck {
    static let state = Mutex(StreamState.stopped)
    static let received = Mutex<[String]>([])

    @MainActor static func main() async throws {
        let suite = "LipSync.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let phoneStore = TestPairingStore(), macStore = TestPairingStore()
        let session = ReadingSession(pairingStore: macStore)
        let viewer = Viewer(reading: session, defaults: defaults)
        let phone = PhoneStream(pairingStore: phoneStore) { status in
            state.withLock { $0 = status }
        } onCaption: { text in received.withLock { $0.append(text) } }
        defer { phone.stop(); viewer.stop() }
        func wait(_ line: Int = #line, until condition: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(6)
            while !condition() {
                precondition(ContinuousClock.now < end, "Timeout at \(line): \(viewer.link), \(session.phase), \(state.withLock { $0 })")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func face(_ time: Double) -> FaceFrame {
            FaceFrame(timestamp: time, isTracked: true, pose: matrix_identity_float4x4,
                      shapes: ["fitGeneration": 1, "jawOpen": 0.6],
                      vertices: [.zero, .zero, .zero], indices: [0,1,2])
        }
        viewer.launch()
        precondition(viewer.showingSetup && !viewer.searching)
        viewer.connect()
        viewer.cancelSetup(dismiss: false)
        precondition(viewer.showingSetup && !viewer.searching && !session.pairingAllowed)
        phone.start(nearby: true, allowPairing: true)
        try await wait { state.withLock { $0 == .listening } }
        viewer.connect()
        try await wait { state.withLock { $0 == .connected } }
        phone.requestPairing()
        func hasCode() -> Bool {
            if case .pairing = session.phase, case .confirm = state.withLock({ $0 }) { return true }
            return false
        }
        try await wait(until: hasCode)
        guard case .confirm(let firstCode, let firstRequest) = state.withLock({ $0 }) else { fatalError() }
        session.approveNearby(code: firstCode)
        phone.allowReading(firstRequest)
        try await wait { session.phase == .preparing }
        phone.stop()
        try await wait { session.phase == .off && state.withLock { $0 == .stopped } }
        precondition(viewer.searching && session.pairingAllowed && !session.approvedOnMac && !session.approvedOnPhone)
        precondition(macStore.load() == nil && phoneStore.load() == nil)
        ReaderProcess.waitForWarmUp = false
        phone.start(nearby: true, allowPairing: true)
        try await wait { state.withLock { $0 == .connected } }
        phone.requestPairing()
        try await wait(until: hasCode)
        print("Cancel and retry after interruption during warm-up passed")
        guard case .confirm(let code, let request) = state.withLock({ $0 }) else { fatalError() }
        precondition(session.phase == .pairing(code))
        phone.send(face(0.1))
        phone.allowReading(request)
        try await wait { session.approvedOnPhone }
        session.approveNearby(code: "wrong")
        precondition(!session.approvedOnMac && macStore.load() == nil && phoneStore.load() == nil)
        precondition(!viewer.tracked && !session.canStart && ReaderProcess.loads == 0)
        session.approveNearby(code: code)
        try await wait { state.withLock { $0 == .reading(sharing: false) } }
        precondition(macStore.load() != nil && macStore.load() == phoneStore.load())
        precondition(!viewer.showingSetup && viewer.nearby && !session.canStart)
        precondition(session.agreement?.supports(.continuous) == true)
        phone.send(face(1))
        try await wait { session.canStart }
        precondition(viewer.frame.vertices.isEmpty && viewer.compactMotion == .init())
        viewer.previewRequested = true
        try await wait {
            phone.send(face(1.1))
            return viewer.frame.indices == [0,1,2]
        }
        viewer.previewRequested = false
        try await wait {
            phone.send(face(1.2))
            return viewer.compactMotion != nil && viewer.frame.vertices.isEmpty
        }
        print("Two-sided approval, saved pairing, compact tracking and on-demand mesh passed")
        // Bursty Wi-Fi holds tracking back for half a second at a time.
        for n in 0..<2 {
            try await Task.sleep(for: .milliseconds(600))
            precondition(viewer.tracked && session.canStart, "A short gap in tracking dropped the face")
            phone.send(face(1.3 + 0.1 * Double(n)))
        }
        phone.send(.absent(at: 1.5))
        let lost = ContinuousClock.now
        try await wait { !viewer.tracked && !session.canStart }
        precondition(lost.duration(to: .now) < .seconds(1), "A reported loss was delayed")
        phone.send(face(1.6))
        try await wait { session.canStart }
        let silent = ContinuousClock.now
        try await wait { !viewer.tracked && !session.canStart }
        precondition(silent.duration(to: .now) > .seconds(1))
        phone.send(face(1.7))
        try await wait { session.canStart }
        print("Tracking rides out Wi-Fi gaps and still ends on loss or silence")
        precondition(phone.startReading())
        try await wait { phone.visualRequest() != nil }
        let token = phone.visualRequest()!
        for n in 0..<19 {
            let t = 2 + 0.04 * Double(n)
            phone.send(face(t))
            phone.sendVisual(token, t, UInt16.max, Data(repeating: UInt8(n), count: ReadingWire.cropBytes))
            try await Task.sleep(for: .milliseconds(40))
        }
        precondition(viewer.compactMotion?.opening == 0.6)
        phone.stopReading()
        try await wait { state.withLock { $0 == .reading(sharing: false) } }
        precondition(received.withLock { $0 == ["Draft", "Finished"] })
        precondition(session.history.map(\.text) == ["Finished"])
        print("Phone hold, motion, draft, final, history and stop passed")
        // A Mac-started reading survives a lost face and resumes on a new track.
        precondition(session.toggleIndicator())
        try await wait { phone.visualRequest() != nil }
        let resumed = phone.visualRequest()!
        precondition(phone.lostFace())
        let crop = Data(repeating: 1, count: ReadingWire.cropBytes)
        for n in 0..<12 {
            phone.send(face(3 + 0.04 * Double(n)))
            phone.sendVisual(resumed, 3 + 0.04 * Double(n), UInt16.max, crop)
            try await Task.sleep(for: .milliseconds(40))
        }
        phone.send(.absent(at: 3.5))
        phone.sendVisual(resumed, 3.5, 0, Data())
        try await wait { !viewer.tracked }
        try await Task.sleep(for: .milliseconds(400))
        precondition(session.phase == .recording && phone.visualRequest() == resumed)
        for n in 0..<12 {
            phone.sendVisual(resumed, 4 + 0.04 * Double(n), 7, crop)
            try await Task.sleep(for: .milliseconds(40))
        }
        precondition(session.toggleIndicator())
        try await wait { state.withLock { $0 == .reading(sharing: false) } }
        precondition(session.history.first?.text == "Finished Finished")
        session.removeHistory(session.history[0])
        print("Mac reading recovered from a lost face over the negotiated link")
        phone.stop()
        try await wait { state.withLock { $0 == .stopped } && session.phase == .off }
        phone.start(nearby: true)
        try await wait { state.withLock { if case .restoring = $0 { true } else { false } } }
        guard case .restoring(let resume) = state.withLock({ $0 }) else { fatalError() }
        phone.resume(resume)
        try await wait { state.withLock { $0 == .reading(sharing: false) } }
        precondition(!session.canStart && ReaderProcess.loads == 1)
        phone.send(face(5))
        try await wait { session.canStart }
        precondition(session.toggleIndicator())
        try await wait { phone.visualRequest() != nil }
        viewer.disconnectPhone()
        try await wait { state.withLock { $0 == .listening } }
        precondition(viewer.phonePaused && !viewer.tracked && !session.canStart && phone.visualRequest() == nil)
        precondition(session.history.count == 1 && session.transcript.isEmpty)
        viewer.reconnectPhone()
        try await wait { state.withLock { if case .restoring = $0 { true } else { false } } }
        guard case .restoring(let reconnect) = state.withLock({ $0 }) else { fatalError() }
        phone.resume(reconnect)
        try await wait { session.phase == .ready && state.withLock { $0 == .reading(sharing: false) } }
        precondition(!viewer.phonePaused && !session.canStart && ReaderProcess.loads == 1)
        phone.send(face(6))
        try await wait { session.canStart }
        precondition(session.toggleIndicator())
        try await wait { phone.visualRequest() != nil }
        print("Disconnect during a hold, one-click reconnect and fresh tracking passed")
        phone.stop()
        try await wait { session.phase == .off && !viewer.tracked }
        precondition(session.history.count == 1 && session.transcript.isEmpty)
        print("Automatic paused reconnect, reader reuse, Mac start and interrupted phrase discard passed")

        session.protocolOffer = ProtocolOffer(version: 99, minimumVersion: 99)
        session.protocolOffer.updateURL = "https://apps.apple.com/app/id1"
        phone.start(nearby: true)
        try await wait { state.withLock { if case .restoring = $0 { true } else { false } } }
        guard case .restoring(let refused) = state.withLock({ $0 }) else { fatalError() }
        phone.resume(refused)
        let refusal = UpdateRequirement(device: .phone, appStore: URL(string: "https://apps.apple.com/app/id1"))
        try await wait { state.withLock { $0 == .updateRequired(refusal) } }
        precondition(session.phase == .off && session.updateRequired == refusal)
        precondition(session.message == "Update LipSync on your iPhone.")
        print("Both sides reported that the iPhone needs an update")
    }
}
#endif
