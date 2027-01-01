import Foundation
import Observation
import Synchronization
import simd

/// State shared between the stream queue, the main actor and the JS thread.
final class DataLink: Sendable {
    static let shared = DataLink()

    struct Message: Sendable {
        let topic: String
        let json: String
        var content: DataValue.Content { .message(topic: topic, json: json) }
    }
    struct Stats: Sendable {
        var fps = 0.0, samples = 0, dropped = 0, queued = 0
    }
    typealias Emit = @Sendable (String, DataValue) -> Void

    private struct State {
        var owner: UUID?
        var emit: Emit?
        var inbox = ChannelInbox<Message>()
        var hearsRaw = false
        var hearsMotion = false
        var motion = ChannelLatest<DataValue.Content>()
        var gate = ChannelSendGate()
        var generation = 0
        var session: Int?
        var receiver: ScriptChannel.Receiver<DataValue.Content>?
        var stats = Stats()
        var frame: FaceFrame?
        var seen = Set<String>()
        var capturing = false
        var stream: PhoneStream?
        var features = ChannelFeatures().load()

        var channel: PhoneStream? { receiver == nil ? nil : stream }
    }
    private let state = Mutex(State())

    // MARK: Module lifetime

    func claim(_ owner: UUID, emit: @escaping Emit) {
        state.withLock {
            $0.owner = owner
            $0.emit = emit
            Self.silence(&$0)
        }
    }

    func release(_ owner: UUID) -> Bool {
        state.withLock {
            guard $0.owner == owner else { return false }
            $0.owner = nil
            $0.emit = nil
            Self.silence(&$0)
            return true
        }
    }

    private static func silence(_ state: inout State) {
        state.inbox.listening = false
        state.hearsRaw = false
        state.hearsMotion = false
        state.motion.reset()
    }

    func listen(_ owner: UUID, to event: String, _ on: Bool) {
        state.withLock {
            guard $0.owner == owner else { return }
            switch event {
            case "onMessage": $0.inbox.listening = on
            case "onRaw": $0.hearsRaw = on
            case "onMotion": $0.hearsMotion = on
            default: break
            }
        }
    }

    var hearsMotion: Bool { state.withLock { $0.hearsMotion && $0.emit != nil } }

    /// At most one motion event waits for JS, carrying the newest frame.
    func emitMotion(_ content: DataValue.Content) {
        let (emit, owner) = state.withLock { state -> (Emit?, UUID?) in
            guard state.hearsMotion, let emit = state.emit, state.motion.put(content) else { return (nil, nil) }
            return (emit, state.owner)
        }
        emit?("onMotion", DataValue(.deferred {
            self.state.withLock { $0.owner == owner ? $0.motion.take() : nil }
        }))
    }

    // MARK: Channel

    func setFeatures(_ names: [String]) -> Bool {
        state.withLock {
            guard let saved = ChannelFeatures().save(names) else { return false }
            $0.features = saved
            return true
        }
    }

    private let sender = DispatchQueue(label: "LipSync.DataLink.send", qos: .utility)

    /// Call on the main actor. Messages leave in call order.
    func send(topic: String, json: String?, done: @escaping @Sendable (Bool) -> Void) {
        guard let json, (1...ChannelSendGate.maxTopicBytes).contains(topic.utf8.count) else { return done(false) }
        enqueue(json.utf8.count + topic.utf8.count, done) { stream in
            guard let payload = ScriptChannel.encode(topic: topic, json: json) else { return false }
            return stream.sendChannel(payload)
        }
    }

    func sendRaw(tag: Double, base64: String, done: @escaping @Sendable (Bool) -> Void) {
        guard ChannelRaw.plausible(tag: tag, base64: base64) else { return done(false) }
        enqueue(base64.utf8.count / 4 * 3, done) { stream in
            guard let raw = ChannelRaw.decode(tag: tag, base64: base64) else { return false }
            return stream.sendExtension(tag: raw.tag, body: raw.body)
        }
    }

    /// Refuses at once whatever can't be sent, before any encoding.
    private func enqueue(_ size: Int, _ done: @escaping @Sendable (Bool) -> Void,
                         _ work: @escaping @Sendable (PhoneStream) -> Bool) {
        let admitted = state.withLock { state -> (PhoneStream, ScriptChannel.Receiver<DataValue.Content>)? in
            guard let stream = state.channel, let receiver = state.receiver,
                  stream.admitsChannel(min(size, ScriptChannel.maxMessageBytes)), state.gate.enter(size)
            else { return nil }
            return (stream, receiver)
        }
        guard let (stream, receiver) = admitted else { return done(false) }
        sender.async {
            let current = self.state.withLock { $0.receiver === receiver }
            let sent = current && stream.admitsChannel(min(size, ScriptChannel.maxMessageBytes)) && work(stream)
            self.state.withLock { $0.gate.leave(size) }
            done(sent)
        }
    }

    func pending() -> [Message] { state.withLock { $0.inbox.drain() } }

    func extend(_ hooks: inout PhoneStreamHooks) {
        let generation = state.withLock { state in
            state.generation += 1
            return state.generation
        }
        hooks.extraFeatures.append(ProtocolFeature.jsChannel.rawValue)
        let earlier = hooks.currentFeatures
        hooks.currentFeatures = { earlier() + self.state.withLock { $0.features } }
        let (session, record, event) = (hooks.onSession, hooks.onExtension, hooks.onEvent)
        hooks.onSession = { agreement, legacy in
            session(agreement, legacy)
            self.sessionChanged(generation, agreement: agreement, legacy: legacy)
        }
        hooks.onExtension = { tag, body in
            record(tag, body)
            let receiver = self.state.withLock { state in
                state.session == generation && (tag == ScriptChannel.tag || state.hearsRaw) ? state.receiver : nil
            }
            receiver?.receive(tag: tag, body: body)
        }
        hooks.onEvent = { next in
            event(next)
            self.observe(next, from: generation)
        }
    }

    private func makeReceiver() -> ScriptChannel.Receiver<DataValue.Content> {
        ScriptChannel.Receiver(prepare: { incoming in
            switch incoming {
            case .message(let message):
                return ScriptChannel.text(message.data).map { Message(topic: message.topic, json: $0).content }
            case let .raw(tag, body):
                return .object([("tag", .number(Double(tag))), ("base64", .string(body.base64EncodedString()))])
            }
        }) { content, ticket in
            let event: String
            let emit = self.state.withLock { state -> Emit? in
                guard ticket.isCurrent else { return nil }
                if case let .message(topic, json) = content {
                    let message = Message(topic: topic, json: json)
                    return state.inbox.receive(message, bytes: json.utf8.count) == nil ? nil : state.emit
                }
                return state.hearsRaw ? state.emit : nil
            }
            if case .message = content { event = "onMessage" } else { event = "onRaw" }
            guard let emit else { return ticket.finish() }
            // The ticket counts against the backlog until JS takes the event.
            emit(event, DataValue(.deferred {
                defer { ticket.finish() }
                return ticket.isCurrent ? content : nil
            }))
        }
    }

    private func sessionChanged(_ generation: Int, agreement: ProtocolAgreement?, legacy: Bool) {
        let opened = agreement != nil || legacy
        let receiver = agreement?.supports(.jsChannel) == true ? makeReceiver() : nil
        let old = state.withLock { state -> ScriptChannel.Receiver<DataValue.Content>? in
            guard opened || state.session == generation else { return nil }
            let old = state.receiver
            state.inbox.clear()
            state.stats = Stats()
            state.session = opened ? generation : nil
            state.receiver = receiver
            return old
        }
        old?.close()
        if opened { DispatchQueue.main.async { MainActor.assumeIsolated { DataHub.shared.follow() } } }
    }

    private func observe(_ event: PhoneStreamEvent, from generation: Int) {
        state.withLock { state in
            guard state.session == generation else { return }
            switch event {
            case .began: state.stats = Stats()
            case let .stats(fps, samples, dropped, queued):
                state.stats = Stats(fps: fps, samples: samples, dropped: dropped, queued: queued)
            case .ended:
                state.stats.fps = 0
                state.stats.queued = 0
            default: break
            }
        }
    }

    // MARK: Frames

    func use(_ stream: PhoneStream) { state.withLock { $0.stream = stream } }

    func store(_ frame: FaceFrame?, capturing: Bool) {
        state.withLock { state in
            state.capturing = capturing
            state.frame = frame
            guard let frame, frame.isTracked else { return }
            if state.seen.count < 1024 {
                for key in frame.shapes.keys where !state.seen.contains(key) { state.seen.insert(key) }
            }
        }
    }

    /// The newest frame while the camera runs.
    func latest() -> FaceFrame? {
        let (frame, stream) = state.withLock { ($0.frame, $0.capturing ? $0.stream : nil) }
        guard let frame else { return nil }
        if let newer = stream?.latestFrame(), newer.timestamp > frame.timestamp { return newer }
        return frame
    }

    /// A reading is in progress, the only time script may see the face.
    var sharing: Bool { state.withLock { $0.stream }?.visualRequest() != nil }

    private func shared() -> FaceFrame? { sharing ? latest() : nil }

    func mesh() -> DataValue.Content {
        guard let frame = shared(), frame.isTracked, !frame.vertices.isEmpty else { return .null }
        var values = [Float]()
        values.reserveCapacity(frame.vertices.count * 3)
        for point in frame.vertices { values.append(point.x); values.append(point.y); values.append(point.z) }
        return .object([("timestamp", .number(frame.timestamp)), ("vertices", .floats(values))])
    }

    func indices() -> DataValue.Content {
        guard let frame = shared(), frame.isTracked, !frame.indices.isEmpty else { return .null }
        return .indices(frame.indices)
    }

    func signalNames() -> [String] {
        let seen = state.withLock { $0.seen }
        return Set(ChannelSignals.standard).union(seen.map(ChannelSignals.canonical)).sorted()
    }

    func stats() -> DataValue.Content {
        guard let stats = state.withLock({ $0.capturing ? $0.stats : nil }) else { return .null }
        return .object([("fps", .number(stats.fps)), ("samples", .number(Double(stats.samples))),
                        ("dropped", .number(Double(stats.dropped))), ("queued", .number(Double(stats.queued))),
                        ("thermal", .string(ChannelThermal.name(ProcessInfo.processInfo.thermalState)))])
    }
}

@MainActor
protocol DataFrameObserver: AnyObject {
    func dataChanged()
}

/// Fans camera frames and connection changes out to native views and JS.
@MainActor
final class DataHub {
    static let shared = DataHub()
    /// Listed in `AppInfo.capabilities`.
    nonisolated static let capabilities = ["data.motion", "data.mesh", "data.stats", "data.channel",
                                           "data.raw", "data.features", "ui.swarm", "ui.mesh"]

    private(set) var frame = FaceFrame.absent(at: 0)
    private(set) var motion = LipMotion.Response()
    private var observers = [ObjectIdentifier: WeakObserver]()
    private struct WeakObserver { weak var value: (any DataFrameObserver)? }

    private var installed = false
    private var options: ChannelMotionOptions?
    private var pacer = ChannelMotionPacer(rate: ChannelMotionOptions.defaultRate)
    private var timer: Timer?
    private var envelope = LipMotion()
    private var lastSent = -Double.infinity
    private var gate = ChannelMotionGate()

    func install() {
        guard !installed else { return }
        installed = true
        follow()
        let earlier = LipSyncCore.onFrame
        LipSyncCore.onFrame = { frame, motion in
            earlier?(frame, motion)
            DataHub.shared.receive(frame, motion)
        }
        let previous = LipSyncCore.extendHooks
        LipSyncCore.extendHooks = { hooks in
            previous?(&hooks)
            DataLink.shared.extend(&hooks)
            // The new stream is assigned once this call returns.
            DispatchQueue.main.async { MainActor.assumeIsolated { DataHub.shared.follow() } }
        }
        watch()
    }

    func follow() { DataLink.shared.use(LipSyncCore.stream) }

    private func watch() {
        let camera = LipSyncCore.camera
        withObservationTracking {
            _ = camera.state
            _ = camera.link
            _ = camera.tracked
        } onChange: {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    DataHub.shared.watch()
                    DataHub.shared.cameraChanged()
                }
            }
        }
    }

    private func cameraChanged() {
        follow()
        let running = LipSyncCore.camera.state == .running
        if !running {
            frame = .absent(at: frame.timestamp)
            motion = .init()
            envelope = LipMotion()
            DataLink.shared.store(nil, capturing: false)
            deliver(frame, motion)
        } else {
            DataLink.shared.store(frame.timestamp > 0 ? frame : nil, capturing: true)
            if !DataLink.shared.sharing { deliver(frame, motion) }
        }
        notify()
    }

    func add(_ observer: any DataFrameObserver) {
        install()
        observers[ObjectIdentifier(observer)] = WeakObserver(value: observer)
    }

    func remove(_ observer: any DataFrameObserver) { observers[ObjectIdentifier(observer)] = nil }

    private func notify() {
        for (key, observer) in observers {
            if let value = observer.value { value.dataChanged() } else { observers[key] = nil }
        }
    }

    private func receive(_ next: FaceFrame, _ response: LipMotion.Response) {
        frame = next
        motion = response
        DataLink.shared.store(next, capturing: true)
        notify()
        if timer == nil { deliver(next, response) }
    }

    // MARK: Motion for JS

    func subscribe(_ next: ChannelMotionOptions?) {
        install()
        follow()
        timer?.invalidate()
        timer = nil
        options = next
        envelope = LipMotion()
        lastSent = -.infinity
        gate = ChannelMotionGate()
        guard let next else { return }
        pacer = ChannelMotionPacer(rate: next.rate)
        guard next.needsFasterFrames else { return }
        let timer = Timer(timeInterval: 1 / next.rate, repeats: true) { _ in
            MainActor.assumeIsolated { DataHub.shared.poll() }
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func poll() {
        guard LipSyncCore.camera.state == .running, DataLink.shared.hearsMotion, let next = DataLink.shared.latest(),
              next.timestamp > lastSent else { return }
        envelope.update(next)
        deliver(next, envelope.response)
    }

    private func deliver(_ frame: FaceFrame, _ motion: LipMotion.Response) {
        guard let options, DataLink.shared.hearsMotion else { return }
        var (frame, motion) = (frame, motion)
        switch gate.decide(reading: DataLink.shared.sharing) {
        case .skip: return
        case .clear:
            frame = .absent(at: frame.timestamp)
            motion = .init()
            pacer = ChannelMotionPacer(rate: options.rate)
        case .share:
            guard pacer.admits(frame.timestamp, tracked: frame.isTracked) else { return }
            lastSent = frame.timestamp
        }
        var fields: [(String, DataValue.Content)] = [
            ("timestamp", .number(frame.timestamp)), ("tracked", .bool(frame.isTracked)),
            ("activity", .number(motion.activity)), ("opening", .number(Double(motion.opening))),
            ("lateral", .number(Double(motion.lateral))),
        ]
        if let signals = options.select(frame.shapes) { fields.append(("signals", .numbers(signals))) }
        if options.pose {
            let c = frame.pose.columns
            fields.append(("pose", .array([c.0, c.1, c.2, c.3].flatMap { column in
                (0..<4).map { DataValue.Content.number(Double(column[$0])) }
            })))
        }
        DataLink.shared.emitMotion(.object(fields))
    }
}
