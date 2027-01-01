import Foundation

/// What the interface asked to receive about face motion.
struct ChannelMotionOptions: Equatable, Sendable {
    static let defaultRate = 15.0
    static let rates = 1.0...30.0
    static let maxSignals = 512

    enum Signals: Equatable, Sendable { case none, all, named([String]) }

    var rate = defaultRate
    var signals = Signals.none
    var pose = false

    /// Nil when the rate isn't a number or too many signals are named.
    init?(rate: Double? = nil, signals: Signals = .none, pose: Bool = false) {
        let rate = rate ?? Self.defaultRate
        guard rate.isFinite else { return nil }
        if case .named(let names) = signals, names.count > Self.maxSignals { return nil }
        self.rate = min(max(rate, Self.rates.lowerBound), Self.rates.upperBound)
        self.signals = signals
        self.pose = pose
    }

    /// The monitor loop in `Camera` runs near 15 Hz.
    var needsFasterFrames: Bool { rate > Self.defaultRate }

    func select(_ shapes: [String: Float]) -> [String: Double]? {
        switch signals {
        case .none: return nil
        case .all:
            var result = [String: Double](minimumCapacity: shapes.count)
            for (key, value) in shapes where value.isFinite { result[ChannelSignals.canonical(key)] = Double(value) }
            return result
        case .named(let names):
            var result = [String: Double](minimumCapacity: names.count)
            for name in names {
                if let value = ChannelSignals.value(name, in: shapes), value.isFinite { result[name] = Double(value) }
            }
            return result
        }
    }
}

/// Spaces deliveries evenly without drifting when frames arrive with jitter.
struct ChannelMotionPacer {
    let interval: Double
    private var due = -Double.infinity
    private var tracked: Bool?

    init(rate: Double) { interval = 1 / rate }

    mutating func admits(_ time: Double, tracked now: Bool) -> Bool {
        guard time.isFinite else { return false }
        // A change in tracking is never held back.
        let changed = tracked != now
        guard changed || time >= due - interval * 0.25 else { return false }
        due = changed || time - due > interval ? time + interval : due + interval
        tracked = now
        return true
    }
}

/// Script sees face data only during a reading, as the consent text promises.
/// One empty frame closes each reading.
struct ChannelMotionGate {
    enum Decision { case share, clear, skip }
    private var open = false

    mutating func decide(reading: Bool) -> Decision {
        defer { open = reading }
        return reading ? .share : open ? .clear : .skip
    }
}

enum ChannelSignals {
    /// ARKit's blend shapes, in the spelling `FaceFrame.signal` accepts.
    static let standard: [String] = {
        let single = ["browInnerUp", "cheekPuff", "jawForward", "jawLeft", "jawOpen", "jawRight",
                      "mouthClose", "mouthFunnel", "mouthLeft", "mouthPucker", "mouthRight",
                      "mouthRollLower", "mouthRollUpper", "mouthShrugLower", "mouthShrugUpper", "tongueOut"]
        let paired = ["browDown", "browOuterUp", "cheekSquint", "eyeBlink", "eyeLookDown", "eyeLookIn",
                      "eyeLookOut", "eyeLookUp", "eyeSquint", "eyeWide", "mouthDimple", "mouthFrown",
                      "mouthLowerDown", "mouthPress", "mouthSmile", "mouthStretch", "mouthUpperUp", "noseSneer"]
        return (single + paired.flatMap { [$0 + "Left", $0 + "Right"] }).sorted()
    }()

    static func canonical(_ key: String) -> String {
        if key.hasSuffix("_L") { return key.dropLast(2) + "Left" }
        if key.hasSuffix("_R") { return key.dropLast(2) + "Right" }
        return key
    }

    static func value(_ key: String, in shapes: [String: Float]) -> Float? {
        if let value = shapes[key] { return value }
        if key.hasSuffix("Left") { return shapes[key.dropLast(4) + "_L"] }
        if key.hasSuffix("Right") { return shapes[key.dropLast(5) + "_R"] }
        return nil
    }
}

/// Adjustments to the particle swarm, clamped to safe ranges.
struct ChannelSwarmLook: Equatable, Sendable {
    var gain: Float
    var speed: Float
    var hue: Float
    var intensity: Float
    var fps: Int

    static func clamp(_ value: Double?, _ range: ClosedRange<Double>, _ fallback: Double) -> Double {
        guard let value, value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    init(gain: Double? = nil, speed: Double? = nil, hue: Double? = nil, intensity: Double? = nil,
         fps: Double? = nil) {
        self.gain = Float(Self.clamp(gain, 0...3, 1))
        self.speed = Float(Self.clamp(speed, 0...4, 1))
        let turn = hue.flatMap { $0.isFinite ? $0.truncatingRemainder(dividingBy: 360) : nil } ?? 0
        self.hue = Float(turn)
        self.intensity = Float(Self.clamp(intensity, 0...3, 1))
        self.fps = Int(Self.clamp(fps, 15...60, 30).rounded())
    }

    static func drive(activity: Double?, opening: Double?, lateral: Double?)
        -> (activity: Double, opening: Float, lateral: Float) {
        (clamp(activity, 0...1, 0), Float(clamp(opening, 0...1, 0)), Float(clamp(lateral, -1...1, 0)))
    }
}

enum ChannelThermal {
    static func name(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
