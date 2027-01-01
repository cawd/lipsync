import Foundation

/// Decides whether a scripted command follows a real user interaction.
/// Times are seconds on a monotonic clock.
struct BridgeGate {
    static let window = 1.0
    /// A quick flick can end before its command arrives.
    static let flickGrace = 0.25

    private var down = Set<Int>()
    private var lastTouch: Double?
    /// Each touch authorizes one reading.
    private var spent = true

    var touching: Bool { !down.isEmpty }

    mutating func began(_ id: Int, at time: Double) {
        down.insert(id)
        lastTouch = time
        spent = false
    }

    mutating func ended(_ id: Int, at time: Double) {
        guard down.remove(id) != nil else { return }
        lastTouch = time
    }

    /// Forget every touch, as when the app leaves the foreground.
    mutating func reset() { self = BridgeGate() }

    func recent(at time: Double, assistive: Bool = false) -> Bool {
        if assistive || touching { return true }
        guard let lastTouch else { return false }
        return time - lastTouch <= Self.window
    }

    /// Consumes the current touch for one reading.
    mutating func authorizeStart(hold: Bool, at time: Double, assistive: Bool = false) -> Bool {
        let limit = hold ? Self.flickGrace : Self.window
        let allowed = !spent && (touching || lastTouch.map { time - $0 <= limit } == true)
        if allowed {
            spent = true
            return true
        }
        // Assistive activations produce no touch. They can't hold a finger down.
        return assistive && !hold
    }
}
