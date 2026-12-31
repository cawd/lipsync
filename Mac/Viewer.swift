import Foundation
import Observation
import Synchronization

@MainActor @Observable
final class Viewer {
    #if LIPSYNC_MESH_PHONE
    let reading = ReadingSession(legacyMeshPhone: true, historyURL: ReadingSession.localHistory)
    #else
    let reading = ReadingSession(historyURL: ReadingSession.localHistory, pairingStore: PairingKeychain())
    #endif
    private(set) var link = USBState.disconnected
    private(set) var frame = FaceFrame.absent(at: 0)
    private(set) var tracked = false
    @ObservationIgnored private var lastArrival = ContinuousClock.now
    @ObservationIgnored private var receiver: USBReceiver?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    private let output = MeasurementStream.requested()

    private enum Event: Sendable {
        case state(USBState)
        case frame(FaceFrame, ContinuousClock.Instant)
        case reading(Data)
        case overrun
    }

    /// Coalesce only adjacent mesh updates on the same track. A reading record,
    /// tracking change or connection boundary must stay in arrival order.
    private final class Inbox: Sendable {
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let pending = Mutex<[Event]>([])

        func push(_ event: Event) {
            pending.withLock { queue in
                if case .overrun = queue.last { return }
                if case .frame(let old, _) = queue.last, case .frame(let new, _) = event,
                   old.isTracked == new.isTracked, old["fitGeneration"] == new["fitGeneration"] {
                    queue.removeLast()
                }
                // A 25 Hz hold alternates samples and mesh updates. Absorb
                // a brief main-thread stall without dropping channel records.
                if queue.count == 128 { queue = [.overrun] }
                else { queue.append(event) }
            }
            wake.yield()
        }

        func drain() -> [Event] {
            pending.withLock { queue in
                defer { queue = [] }
                return queue
            }
        }
    }

    /// Pairing belongs to the app, independent of any visible window or panel.
    func start(socketPath: String = "/var/run/usbmuxd") {
        guard receiver == nil else { return }
        let inbox = Inbox()
        let receiver = USBReceiver(
            socketPath: socketPath,
            onFrame: { inbox.push(.frame($0, .now)) },
            onState: { inbox.push(.state($0)) },
            onReading: { inbox.push(.reading($0)) }
        )
        self.receiver = receiver
        reading.receiver = receiver
        listener = Task { [weak self] in
            for await _ in inbox.signals {
                guard !Task.isCancelled, let self else { return }
                for event in inbox.drain() { consume(event) }
            }
        }
        receiver.start()
    }

    func stop() {
        listener?.cancel()
        listener = nil
        receiver?.stop()
        receiver = nil
        reading.disconnected()
        reading.receiver = nil
        link = .disconnected
        clearFace()
    }

    private func consume(_ event: Event) {
        switch event {
        case .overrun:
            reading.disconnected()
            receiver?.resetConnection()
            link = .error("The stream fell behind. Reconnecting")
            clearFace()
        case .reading(let payload):
            reading.receive(payload)
        case .state(let state):
            link = state
            if state != .connected {
                reading.disconnected()
                clearFace()
            }
        case .frame(let next, let arrival):
            if link != .connected { link = .connected }
            guard arrival.duration(to: .now) < .milliseconds(250) else {
                if tracked { clearFace() }
                return
            }
            lastArrival = arrival
            frame = next
            reading.track(next)
            output?.submit(next)
            if next.isTracked != tracked { setTracked(next.isTracked) }
        }
    }

    private func clearFace() {
        let wasTracked = frame.isTracked
        frame = .absent(at: 0)
        setTracked(false)
        reading.track(frame)
        if wasTracked { output?.submit(frame) }
    }

    private func setTracked(_ value: Bool) {
        tracked = value
        watchdog?.cancel()
        watchdog = nil
        guard value else { return }
        watchdog = Task { [weak self] in
            while let arrival = self?.lastArrival {
                do { try await Task.sleep(until: arrival + .milliseconds(250), clock: .continuous) }
                catch { return }
                guard !Task.isCancelled else { return }
                if self?.lastArrival == arrival {
                    self?.clearFace()
                    return
                }
            }
        }
    }
}
