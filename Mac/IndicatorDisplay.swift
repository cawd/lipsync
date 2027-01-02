import CoreGraphics
import Foundation

/// One connected display. Frames are in AppKit points, which already
/// account for each display's scale and origin.
struct IndicatorDisplay: Equatable {
    /// Stable across reconnects, so each display keeps its own position.
    let id: String
    let frame: CGRect
    let visibleFrame: CGRect

    init(id: String, frame: CGRect, visibleFrame: CGRect? = nil) {
        self.id = id
        self.frame = frame
        self.visibleFrame = visibleFrame ?? frame
    }

    /// Converts a top-left based rectangle, as Accessibility and the window
    /// server report it, into AppKit coordinates.
    static func flipped(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The display holding most of `rect`. Ties go to the earlier display.
    static func holding(_ rect: CGRect, in displays: [Self]) -> Self? {
        guard !rect.isNull, !rect.isInfinite, rect.width > 0, rect.height > 0 else { return nil }
        var best: (display: Self, area: CGFloat)?
        for display in displays {
            let shared = display.frame.intersection(rect)
            guard !shared.isNull else { continue }
            let area = shared.width * shared.height
            if area > (best?.area ?? 0) { best = (display, area) }
        }
        return best?.display
    }

    /// The display under `point`. The pointer can rest on the top and right
    /// edges, which a rectangle normally excludes.
    static func containing(_ point: CGPoint, in displays: [Self]) -> Self? {
        displays.first { $0.frame.contains(point) }
            ?? displays.first { $0.frame.insetBy(dx: -1, dy: -1).contains(point) }
    }

    /// The display under the center of `rect`, or else the nearest one.
    static func nearest(to rect: CGRect, in displays: [Self]) -> Self? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        func distance(_ display: Self) -> CGFloat {
            let f = display.frame
            return hypot(max(f.minX - center.x, 0, center.x - f.maxX), max(f.minY - center.y, 0, center.y - f.maxY))
        }
        return containing(center, in: displays) ?? displays.min { distance($0) < distance($1) }
    }

    /// Where the user is working: the focused window's display, then the
    /// pointer's, then the primary display, which comes first.
    static func active(in displays: [Self], window: () -> CGRect?, pointer: () -> CGPoint) -> Self? {
        guard displays.count > 1 else { return displays.first }
        if let window = window(), let display = holding(window, in: displays) { return display }
        return containing(pointer(), in: displays) ?? displays.first
    }

    /// The frontmost ordinary window of `owner` in a window server list,
    /// which runs front to back.
    static func frontWindow(of owner: pid_t, in list: [[String: Any]], primaryHeight: CGFloat) -> CGRect? {
        for info in list {
            guard info[kCGWindowOwnerPID as String] as? pid_t == owner,
                  info[kCGWindowLayer as String] as? Int == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  isUsable(rect) else { continue }
            return flipped(rect, primaryHeight: primaryHeight)
        }
        return nil
    }

    /// Skips the slivers and helper windows some apps keep on screen.
    static func isUsable(_ rect: CGRect) -> Bool { rect.width >= 60 && rect.height >= 40 }
}

/// Remembers which display the pill is on for one appearance.
struct IndicatorHome {
    private(set) var current: IndicatorDisplay?

    /// Whether moving between modes should look for the active display again.
    /// A prompt or notice that follows a reading stays where that reading was.
    static func chooses(from previous: IndicatorMode, to next: IndicatorMode, fromPill: Bool = false) -> Bool {
        switch next {
        case .hidden: false
        case .reading: !fromPill && previous != .reading
        case .seeking: previous != .seeking
        case .learning, .notice: previous == .hidden
        }
    }

    /// Picks the display the user is on now.
    mutating func choose(in displays: [IndicatorDisplay], window: () -> CGRect?, pointer: () -> CGPoint) -> IndicatorDisplay? {
        current = IndicatorDisplay.active(in: displays, window: window, pointer: pointer)
        return current
    }

    /// Follows a change in the display arrangement. The pill stays on its
    /// display while that one is connected and otherwise picks again.
    mutating func revalidate(in displays: [IndicatorDisplay], window: () -> CGRect?, pointer: () -> CGPoint) -> IndicatorDisplay? {
        if let id = current?.id, let same = displays.first(where: { $0.id == id }) {
            current = same
            return same
        }
        return choose(in: displays, window: window, pointer: pointer)
    }

    /// The user dragged the pill here.
    mutating func settle(on display: IndicatorDisplay) { current = display }
}

/// Saved edge positions. A display the pill was never dragged on uses the
/// position chosen most recently.
struct IndicatorPositions {
    let defaults: UserDefaults
    private static let latest = "indicatorDisplay"

    func placement(on display: IndicatorDisplay) -> IndicatorPlacement {
        let saved = saved(display.id) ?? defaults.string(forKey: Self.latest).flatMap(saved)
        return IndicatorPlacement.restore(saved, in: display.visibleFrame)
    }

    func save(_ placement: IndicatorPlacement, on display: IndicatorDisplay) {
        defaults.set(display.id, forKey: Self.latest)
        defaults.set(placement.savedPosition, forKey: "indicatorEdge.\(display.id)")
    }

    private func saved(_ id: String) -> [Double]? {
        let saved = defaults.array(forKey: "indicatorEdge.\(id)") as? [Double]
            ?? IndicatorPlacement.migrate(defaults.array(forKey: "indicatorPosition.\(id)") as? [Double])
        guard let saved, saved.count == 2, saved.allSatisfy({ (0...1).contains($0) }) else { return nil }
        return saved
    }
}
