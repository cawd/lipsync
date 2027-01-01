import CoreGraphics
import Foundation

/// A short explanation shown in the pill after a reading went wrong.
struct IndicatorNotice: Equatable {
    enum Kind: Equatable { case hint, problem }
    let text: String
    let kind: Kind

    /// Long enough to read once, short enough to stay out of the way.
    var lifetime: TimeInterval {
        let reading = 1.2 + Double(text.count) * 0.045
        return kind == .hint ? min(3.5, max(2.2, reading)) : min(6, max(4, reading + 1))
    }
}

enum IndicatorMode: Equatable {
    /// `seeking` answers a shortcut pressed while no face is in view.
    case hidden, reading, seeking, learning, notice(IndicatorNotice)

    var isVisible: Bool { self != .hidden }
}

/// Decides what the pill shows. Time is passed in so tests stay deterministic.
struct IndicatorPresence {
    private(set) var reading = false
    private(set) var learning = false
    private(set) var notice: IndicatorNotice?
    private(set) var seeking = false
    private var deadline: TimeInterval?
    private var held = false
    var enabled = true

    static let resumeGrace: TimeInterval = 1.5
    static let seekTime: TimeInterval = 2
    /// How long the pill stays once the face is found.
    static let foundTime: TimeInterval = 0.7

    var mode: IndicatorMode {
        guard enabled else { return .hidden }
        if reading { return .reading }
        if learning { return .learning }
        if seeking { return .seeking }
        if let notice { return .notice(notice) }
        return .hidden
    }

    /// When `tick` next has something to do.
    var expiry: TimeInterval? { deadline }

    /// Returns false when the pill can't show this now.
    mutating func seek(at now: TimeInterval) -> Bool {
        guard enabled, !reading, !learning, notice?.kind != .problem else { return false }
        notice = nil
        seeking = true
        deadline = now + Self.seekTime
        return true
    }

    mutating func found(at now: TimeInterval) {
        guard seeking, let deadline else { return }
        self.deadline = min(deadline, now + Self.foundTime)
    }

    mutating func setReading(_ active: Bool) {
        if active && !reading { clearNotice() }
        reading = active
    }

    mutating func setLearning(_ open: Bool, at now: TimeInterval) {
        guard open != learning else { return }
        learning = open
        // A notice waits behind the prompt and gets its full time afterwards.
        if open && seeking { clearNotice() }
        if open { deadline = nil } else { arm(at: now) }
    }

    mutating func post(_ next: IndicatorNotice, at now: TimeInterval) {
        guard enabled, !reading else { return }
        // A passing hint never replaces a problem with typed text.
        if notice?.kind == .problem && next.kind == .hint { return }
        seeking = false
        notice = next
        arm(at: now)
    }

    mutating func hold(_ inside: Bool, at now: TimeInterval) {
        guard inside != held else { return }
        held = inside
        guard notice != nil, !learning else { return }
        deadline = inside ? nil : now + Self.resumeGrace
    }

    mutating func tick(at now: TimeInterval) {
        if let deadline, now >= deadline { clearNotice() }
    }

    mutating func clearNotice() {
        notice = nil
        seeking = false
        deadline = nil
    }

    private mutating func arm(at now: TimeInterval) {
        guard let notice, !learning, !held else { deadline = nil; return }
        deadline = now + notice.lifetime
    }
}

/// Timing shared by the pill and the prompt that grows out of it.
enum IndicatorTiming {
    static let open = IndicatorSpring(response: 0.42, damping: 0.78)
    static let morph = IndicatorSpring(response: 0.42, damping: 0.84)
    static let close = IndicatorSpring(response: 0.3, damping: 1)
    static let promptOpen = IndicatorSpring(response: 0.46, damping: 0.78)
    static let promptClose: TimeInterval = 0.3
    /// The pill starts to leave as the folding card reaches it.
    static let handoff: TimeInterval = 0.16
    static let reduced: TimeInterval = 0.18
    static let tint = IndicatorSpring(response: 0.6, damping: 1)
    /// Tracking dropouts shorter than this don't recolor the pill.
    static let lostDelay: TimeInterval = 0.3
}

struct IndicatorSpring: Equatable {
    var response: Double
    var damping: Double
}

/// One damped spring, advanced exactly so any frame rate gives the same path.
struct IndicatorChannel: Equatable {
    var value: Double
    var velocity = 0.0
    var target: Double
    var spring = IndicatorTiming.open
    var tolerance = 0.002

    init(_ value: Double, tolerance: Double = 0.002) {
        self.value = value
        target = value
        self.tolerance = tolerance
    }

    var settled: Bool { value == target && velocity == 0 }

    mutating func snap(_ next: Double) {
        value = next
        target = next
        velocity = 0
    }

    mutating func aim(_ next: Double, _ spring: IndicatorSpring) {
        target = next
        self.spring = spring
    }

    mutating func advance(_ dt: Double) {
        guard !settled, dt > 0 else { return }
        let w = 2 * Double.pi / spring.response
        let z = spring.damping
        let x0 = value - target, v0 = velocity
        if z < 1 {
            let a = z * w, b = w * (1 - z * z).squareRoot()
            let decay = exp(-a * dt), c = cos(b * dt), s = sin(b * dt)
            let k = (v0 + a * x0) / b
            value = target + decay * (x0 * c + k * s)
            velocity = decay * ((k * b - a * x0) * c - (x0 * b + a * k) * s)
        } else {
            let decay = exp(-w * dt), k = v0 + w * x0
            value = target + decay * (x0 + k * dt)
            velocity = decay * (v0 - w * k * dt)
        }
        if abs(value - target) < tolerance && abs(velocity) < tolerance * 20 { snap(target) }
    }

    mutating func fade(_ dt: Double) {
        let step = dt / IndicatorTiming.reduced
        velocity = 0
        value = value < target ? min(target, value + step) : max(target, value - step)
    }
}

/// Everything drawn in one frame of the pill.
struct IndicatorFrame: Equatable {
    /// Capsule in AppKit screen coordinates.
    var rect = CGRect.zero
    var radius: CGFloat = 0
    var opacity = 0.0
    var swarm = 0.0
    var bar = 0.0
    var text = 0.0
    /// 1 while the surface carries the swarm.
    var live = 0.0
    /// 1 while a reading waits for the face to return.
    var lost = 0.0
}

/// The pill's continuous motion between modes. Every change retargets the
/// same springs, so an interrupted transition carries on from where it is.
struct IndicatorMotion {
    static let inset: CGFloat = 2
    static let noticeRadius: CGFloat = 14
    /// How far toward the edge the pill travels as it comes and goes.
    static let travel: CGFloat = 8
    /// Room around the resting shapes for overshoot and shadow.
    static let slack: CGFloat = 6

    private(set) var mode = IndicatorMode.hidden
    private(set) var placement = IndicatorPlacement.standard
    private(set) var area = CGRect(x: 0, y: 0, width: 1280, height: 800)
    private(set) var noticeSize = CGSize(width: 200, height: 36)
    var reduceMotion = false

    private var width = IndicatorChannel(0, tolerance: 0.05)
    private var height = IndicatorChannel(0, tolerance: 0.05)
    private var round = IndicatorChannel(1)
    private var presence = IndicatorChannel(0)
    private var swarm = IndicatorChannel(0)
    private var bar = IndicatorChannel(0)
    private var text = IndicatorChannel(0)
    private var live = IndicatorChannel(0)
    private var lost = IndicatorChannel(0)
    private var delay: TimeInterval = 0
    private var pending: IndicatorMode?

    init() { reset() }

    var target: IndicatorMode { pending ?? mode }

    var isLost: Bool { lost.target > 0 }
    var isHidden: Bool { target == .hidden && presence.value <= 0 }

    var isSettled: Bool {
        pending == nil && [width, height, round, presence, swarm, bar, text, live, lost].allSatisfy(\.settled)
    }

    /// The box the pill rests in for a mode, including its inset.
    func box(for mode: IndicatorMode) -> CGRect {
        switch mode {
        case .reading, .seeking: placement.frame(in: area, active: true)
        case .learning: placement.frame(in: area, active: false)
        case .notice: placement.frame(in: area, size: noticeSize)
        case .hidden: placement.frame(in: area, size: seed)
        }
    }

    private var seed: CGSize {
        placement.vertical ? CGSize(width: 14, height: 30) : CGSize(width: 30, height: 14)
    }

    /// Where the prompt attaches.
    var anchor: CGRect { box(for: .learning) }

    /// Window bounds that hold the current shape and where it is going.
    var canvas: CGRect {
        var bounds = box(for: .reading).union(box(for: target)).union(box(for: mode))
        if !isHidden { bounds = bounds.union(current) }
        let out = placement.outward
        bounds = bounds.insetBy(dx: -Self.slack, dy: -Self.slack)
        bounds = bounds.union(bounds.offsetBy(dx: out.dx * Self.travel, dy: out.dy * Self.travel))
        return bounds.intersection(area.insetBy(dx: -1, dy: -1)).integral
    }

    private var current: CGRect {
        placement.frame(in: area, size: CGSize(width: max(4, width.value), height: max(4, height.value)))
    }

    mutating func place(_ placement: IndicatorPlacement, in area: CGRect, notice: CGSize? = nil) {
        let turned = placement.vertical != self.placement.vertical
        self.placement = placement
        self.area = area
        if let notice { noticeSize = notice }
        if turned {
            swap(&width, &height)
        }
        let size = shape(for: mode)
        if isSettled || turned || reduceMotion {
            width.snap(size.width)
            height.snap(size.height)
        } else {
            width.target = size.width
            height.target = size.height
        }
    }

    private func shape(for mode: IndicatorMode) -> CGSize {
        box(for: mode).size
    }

    mutating func reset() {
        mode = .hidden
        pending = nil
        delay = 0
        width.snap(seed.width)
        height.snap(seed.height)
        round.snap(1)
        for path in [\Self.presence, \.swarm, \.bar, \.text, \.live, \.lost] { self[keyPath: path].snap(0) }
    }

    mutating func show(_ next: IndicatorMode, notice: CGSize? = nil, after wait: TimeInterval = 0) {
        if let notice { noticeSize = notice }
        guard next != target else { return }
        pending = nil
        delay = 0
        if wait > 0 && !reduceMotion && mode.isVisible {
            pending = next
            delay = wait
            return
        }
        begin(next)
    }

    private mutating func begin(_ next: IndicatorMode) {
        let previous = mode
        mode = next
        let appearing = presence.value <= 0.001
        if reduceMotion {
            presence.target = next.isVisible ? 1 : 0
            presence.velocity = 0
            guard next.isVisible else { return }
            let size = shape(for: next)
            width.snap(size.width)
            height.snap(size.height)
            round.snap(roundness(next))
            let mix = weights(next)
            for (path, value) in zip([\Self.swarm, \.bar, \.text, \.live], mix) {
                if appearing { self[keyPath: path].snap(value) } else { self[keyPath: path].target = value }
            }
            return
        }
        let size = shape(for: next)
        let spring = !next.isVisible ? IndicatorTiming.close : appearing ? IndicatorTiming.open : IndicatorTiming.morph
        // The long side follows a touch later, so the pill unfolds along its edge.
        let lead = IndicatorSpring(response: spring.response * 0.85, damping: spring.damping)
        let lag = IndicatorSpring(response: spring.response * 1.08, damping: spring.damping)
        let unfolds = appearing || !next.isVisible
        let across = unfolds ? lead : spring, along = unfolds ? lag : spring
        width.aim(size.width, placement.vertical ? across : along)
        height.aim(size.height, placement.vertical ? along : across)
        round.aim(roundness(next), spring)
        presence.aim(next.isVisible ? 1 : 0, next.isVisible
                     ? IndicatorSpring(response: 0.3, damping: 1)
                     : IndicatorSpring(response: 0.34, damping: 1))
        // Leaving keeps its content, which shrinks away with the capsule.
        guard next.isVisible else { return }
        let mix = weights(next)
        for (path, value) in zip([\Self.swarm, \.bar, \.text, \.live], mix) {
            if appearing || previous == .hidden && presence.value < 0.2 {
                self[keyPath: path].snap(value)
            } else {
                // Old content clears quickly and new content arrives as room opens.
                self[keyPath: path].aim(value, IndicatorSpring(response: value > 0 ? 0.36 : 0.16, damping: 1))
            }
        }
    }

    /// A color change involves no movement, so it eases even with Reduce Motion.
    mutating func setLost(_ missing: Bool) {
        let value: Double = missing ? 1 : 0
        if presence.value <= 0.001 { lost.snap(value) } else { lost.aim(value, IndicatorTiming.tint) }
    }

    private func roundness(_ mode: IndicatorMode) -> Double {
        if case .notice = mode { return 0 }
        return 1
    }

    private func weights(_ mode: IndicatorMode) -> [Double] {
        switch mode {
        case .reading, .seeking: [1, 0, 0, 1]
        case .learning: [0, 1, 0, 0]
        case .notice: [0, 0, 1, 0]
        case .hidden: [0, 0, 0, 0]
        }
    }

    mutating func advance(_ dt: TimeInterval) {
        var dt = dt
        if let next = pending {
            delay -= dt
            if delay <= 0 {
                pending = nil
                begin(next)
            }
        }
        dt = max(0, dt)
        lost.advance(dt)
        if reduceMotion {
            width.snap(width.target)
            height.snap(height.target)
            round.snap(round.target)
            for path in [\Self.presence, \.swarm, \.bar, \.text, \.live] { self[keyPath: path].fade(dt) }
        } else {
            for path in [\Self.width, \.height, \.round, \.presence, \.swarm, \.bar, \.text, \.live] {
                self[keyPath: path].advance(dt)
            }
        }
        if mode == .hidden && pending == nil && presence.value < 0.01 { reset() }
    }

    var frame: IndicatorFrame {
        func unit(_ v: Double) -> Double { min(1, max(0, v)) }
        func ramp(_ v: Double, _ from: Double, _ to: Double) -> Double {
            let t = unit((v - from) / (to - from))
            return t * t * (3 - 2 * t)
        }
        let p = unit(presence.value)
        var rect = current.insetBy(dx: Self.inset, dy: Self.inset)
        var result = IndicatorFrame()
        result.live = unit(live.value)
        result.lost = unit(lost.value)
        if reduceMotion {
            result.opacity = p
            result.swarm = unit(swarm.value)
            result.bar = unit(bar.value)
            result.text = unit(text.value)
        } else {
            let out = placement.outward
            let shift = Self.travel * (1 - p)
            rect = rect.offsetBy(dx: out.dx * shift, dy: out.dy * shift)
            result.opacity = ramp(p, 0.05, 0.7)
            // Content shows only once the capsule has room for it.
            func fit(_ goal: CGSize) -> Double {
                unit(min(rect.width / max(1, goal.width - 2 * Self.inset),
                         rect.height / max(1, goal.height - 2 * Self.inset)))
            }
            result.swarm = unit(swarm.value) * ramp(fit(shape(for: .reading)), 0.45, 0.9)
            result.bar = unit(bar.value) * ramp(p, 0.4, 0.9)
            result.text = ramp(unit(text.value), 0.3, 1) * ramp(fit(noticeSize), 0.7, 0.97) * ramp(p, 0.5, 0.95)
        }
        let full = min(rect.width, rect.height) / 2
        let soft = min(full, Self.noticeRadius)
        result.radius = soft + (full - soft) * unit(round.value)
        result.rect = rect
        return result
    }
}
