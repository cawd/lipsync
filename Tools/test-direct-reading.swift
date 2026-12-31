// sh Tools/test-direct-reading.sh. This validates delivery, not speech accuracy.
// No real user defaults, keychain, history, clipboard, cursor or camera.
#if APPCLIP && LIPSYNC_CLIP_PREVIEW && LIPSYNC_LOOPBACK_TEST
import Foundation
import simd
import Synchronization

@main enum DirectReading {
    static let state = Mutex(StreamState.stopped)
    static let captions = Mutex<[String]>([])

    // Same localized animated rectangle as ReaderProcessCheck. Any output
    // words are incidental. Only compare the two devices' copies in memory.
    static func sample(_ n: Int) -> Data {
        var pair = Data(repeating: 120, count: ReadingWire.cropBytes)
        let h = 2 + (n % 7)
        for y in (44 - h)..<(44 + h) {
            for x in 25..<63 { pair[(88 + y) * 88 + x] = 45 }
        }
        return pair
    }

    static func face(_ time: Double) -> FaceFrame {
        FaceFrame(timestamp: time, isTracked: true, pose: matrix_identity_float4x4,
                  shapes: ["fitGeneration": 1, "jawOpen": 0.6],
                  vertices: [.zero, .zero, .zero], indices: [0, 1, 2])
    }

    @MainActor static func main() async throws {
        let suite = "LipSync.preview.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let phoneStore = TestPairingStore(), macStore = TestPairingStore()
        let session = ReadingSession(pairingStore: macStore)
        let viewer = Viewer(reading: session, defaults: defaults)
        let phone = PhoneStream(pairingStore: phoneStore) { status in
            state.withLock { $0 = status }
        } onCaption: { text in captions.withLock { $0.append(text) } }
        var insertions: [String] = []
        session.captureInsertion = { { text in insertions.append(text); return nil } }
        defer { viewer.stop(); phone.stop() }
        func wait(_ timeout: Int = 8, line: Int = #line, until condition: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(timeout)
            while !condition() {
                precondition(ContinuousClock.now < end, "Timeout on line \(line) / \(viewer.link) / \(session.message ?? "no message")")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func ready() -> Bool {
            session.phase == .ready && state.withLock { $0 == .reading(sharing: false) }
        }
        func restore() async throws {
            let start = ContinuousClock.now
            phone.start(nearby: true)
            try await wait { state.withLock { if case .restoring = $0 { true } else { false } } }
            guard case .restoring(let request) = state.withLock({ $0 }) else { fatalError() }
            phone.resume(request)
            try await wait(90, until: ready)
            precondition(!session.canStart && phone.visualRequest() == nil && !viewer.showingSetup)
            precondition(phoneStore.load() == macStore.load() && macStore.load() != nil)
            print("Paused authenticated reconnect", start.duration(to: .now))
        }
        func hold(start: Double, fromPhone: Bool, count: Int, drop: Bool = false) async throws {
            let completed = session.history.count
            captions.withLock { $0.removeAll() }
            phone.send(face(start))
            try await wait { session.canStart }
            let before = ContinuousClock.now
            if fromPhone { precondition(phone.startReading()) }
            else { precondition(session.toggleIndicator()) }
            try await wait { phone.visualRequest() != nil }
            let token = phone.visualRequest()!
            let capture = ContinuousClock.now
            var draftAfter: Duration?
            for index in 0..<count {
                let time = start + Double(index + 1) * 0.04
                phone.send(face(time))
                phone.sendVisual(token, time, .max, sample(index))
                try await Task.sleep(until: capture + .milliseconds(40 * (index + 1)), clock: .continuous)
                if draftAfter == nil && captions.withLock({ !$0.isEmpty }) {
                    draftAfter = before.duration(to: .now)
                }
            }
            try await wait { session.frameCount == count }
            precondition(session.history.count == completed && insertions.count == completed)
            guard let draftAfter else { fatalError("No live draft at \(count) frames") }
            precondition(captions.withLock { !$0.isEmpty && $0.last == session.transcript })
            if drop {
                phone.stop()
                try await wait { state.withLock { $0 == .stopped } && session.phase == .off }
                precondition(session.transcript.isEmpty && !viewer.tracked && session.frameCount == 0)
                try await restore()
                precondition(session.history.count == completed && insertions.count == completed)
                print("Interrupted phrase discarded without insertion")
                return
            }
            let released = ContinuousClock.now
            if fromPhone { phone.stopReading() } else { session.release() }
            try await wait(90, until: ready)
            precondition(phone.visualRequest() == nil)
            precondition(!session.transcript.isEmpty && session.history.first?.text == session.transcript)
            precondition(session.history.count == completed + 1 && insertions.count == completed + 1)
            precondition(insertions.last == session.transcript)
            precondition(captions.withLock { $0.count >= 2 && $0.last == session.transcript })
            print(fromPhone ? "Phone hold" : "Mac hold", count, "frames, first draft", draftAfter,
                  "release to matched caption, history and test insertion", released.duration(to: .now))
        }

        let begin = ContinuousClock.now
        viewer.launch(offerClip: true)
        precondition(viewer.showingSetup && !viewer.searching && PhoneStream.previewWireless)
        phone.start(nearby: true, allowPairing: true)
        try await wait { state.withLock { $0 == .listening } }
        guard let hex = ProcessInfo.processInfo.environment["LIPSYNC_SETUP_KEY"],
              let launchKey = SetupKey.decode(hex), PhoneStream.hasSetupKey else { fatalError() }
        viewer.connectPreview(.init(host: "127.0.0.1", port: FaceWire.port, setupKey: launchKey))
        try await wait { state.withLock { if case .restoring = $0 { true } else { false } } }
        guard case .restoring(let approval) = state.withLock({ $0 }) else { fatalError() }
        precondition(session.phase == .off && !session.pairingAllowed && !session.canStart)
        phone.resume(UUID()) // A stale tap cannot approve a replacement request.
        try await Task.sleep(for: .milliseconds(150))
        precondition(phoneStore.load() == nil && macStore.load() == nil && !session.canStart)
        var consent = ScanApproval()
        consent.allow(UUID(), on: .restoring(approval))
        precondition(!consent.granted)
        consent.allow(approval, on: .restoring(approval))
        precondition(consent.granted && !consent.canResume)
        // Reproduce a connection lost while iOS is showing the camera prompt.
        phone.stop()
        try await wait { state.withLock { $0 == .stopped } }
        phone.start(nearby: true, allowPairing: true)
        try await wait { state.withLock { if case .restoring = $0 { true } else { false } } }
        guard case .restoring(let retry) = state.withLock({ $0 }) else { fatalError() }
        precondition(retry != approval && consent.granted && !consent.canResume)
        phone.resume(approval)
        try await Task.sleep(for: .milliseconds(100))
        precondition(session.phase == .off && phoneStore.load() == nil && macStore.load() == nil)
        consent.cameraReady()
        consent.cameraStopped()
        precondition(!consent.canResume)
        consent.cameraReady()
        precondition(consent.canResume)
        phone.resume(retry)
        try await wait(90, until: ready)
        precondition(!consent.canResume)
        print("One approval survived interrupted camera startup and a fresh authenticated connection")
        precondition(phoneStore.load() != nil && macStore.load() == phoneStore.load() && viewer.nearby)
        precondition(!PhoneStream.hasSetupKey && macStore.load() != launchKey)
        print("Authenticated scan, phone consent and real reader warmup", begin.duration(to: .now))
        try await hold(start: 1, fromPhone: true, count: 56)
        let credential = macStore.load()
        viewer.disconnectPhone()
        try await wait { state.withLock { $0 == .listening } }
        precondition(viewer.phonePaused && !viewer.tracked && session.phase == .off)
        viewer.reconnectPreview() // app activation or wake
        viewer.presentSetup()
        viewer.cancelSetup(dismiss: true)
        precondition(viewer.phonePaused && viewer.link == .disconnected && session.receiver == nil)
        let paused = Viewer(reading: ReadingSession(pairingStore: macStore), defaults: defaults)
        paused.launch(offerClip: true)
        paused.reconnectPreview()
        precondition(paused.phonePaused && paused.reading.receiver == nil && !paused.showingSetup)
        viewer.reconnectPhone()
        viewer.reconnectPhone()
        try await wait { state.withLock { if case .restoring = $0 { true } else { false } } }
        guard case .restoring(let resume) = state.withLock({ $0 }) else { fatalError() }
        phone.resume(resume)
        try await wait(90, until: ready)
        precondition(!session.canStart && !viewer.phonePaused && !viewer.showingSetup && macStore.load() == credential)
        print("Manual disconnect survived wake, setup cancellation and relaunch. Reconnected without a code.")
        try await hold(start: 5, fromPhone: false, count: 40, drop: true)
        try await hold(start: 8, fromPhone: false, count: 46)
        phone.stop()
        try await wait { session.phase == .off && state.withLock { $0 == .stopped } }
        try await restore()
        precondition(insertions.count == 2 && session.history.count == 2)
        viewer.presentSetup()
        precondition(ready() && !viewer.showingSetup)
        print("A stale setup action kept the ready session intact")

        viewer.stop()
        session.disable()
        try await wait { state.withLock { $0 == .listening } }
        let next = ReadingSession(pairingStore: macStore)
        let relaunched = Viewer(reading: next, defaults: defaults)
        defer { relaunched.stop(); next.disable() }
        let restart = ContinuousClock.now
        relaunched.launch(offerClip: true)
        precondition(!relaunched.showingSetup && !next.pairingAllowed)
        try await wait { state.withLock { if case .restoring = $0 { true } else { false } } }
        guard case .restoring(let request) = state.withLock({ $0 }) else { fatalError() }
        phone.resume(request)
        try await wait(90) { next.phase == .ready && state.withLock { $0 == .reading(sharing: false) } }
        precondition(!next.canStart && !relaunched.showingSetup && next.history.isEmpty)
        phone.send(face(15))
        try await wait { next.canStart }
        print("Relaunch to authenticated ready with a cold reader and no QR", restart.duration(to: .now))
        relaunched.forgetPhone()
        precondition(!next.remembersPhone && macStore.load() == nil)
        relaunched.reconnectPreview()
        precondition(relaunched.link == .disconnected && next.phase == .off)
        print("Forget prevented another reconnect")
        print("Encrypted direct transport and real reader passed with synthetic input.")
    }
}
#endif
