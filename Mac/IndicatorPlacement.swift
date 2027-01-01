import CoreGraphics
import Foundation

struct IndicatorPlacement: Equatable {
    // AppKit coordinates start at the lower left. One fraction is always
    // zero or one. A corner belongs to the horizontal edge.
    private let x, y: CGFloat
    /// Vertically centered on the right edge.
    static let standard = Self(x: 1, y: 0.5)
    static let margin: CGFloat = 8

    var vertical: Bool { y > 0 && y < 1 }
    var savedPosition: [Double] { [x, y] }

    /// Unit step from the pill toward its screen edge, in AppKit coordinates.
    var outward: CGVector {
        if vertical { return CGVector(dx: x < 0.5 ? -1 : 1, dy: 0) }
        return CGVector(dx: 0, dy: y < 0.5 ? -1 : 1)
    }

    /// Positions saved before the default moved. One left on the old
    /// default corner follows the new default.
    static func migrate(_ legacy: [Double]?) -> [Double]? {
        legacy == [1, 0] ? nil : legacy
    }

    static func restore(_ saved: [Double]?, in area: CGRect) -> Self {
        guard let saved, saved.count == 2, saved.allSatisfy({ (0...1).contains($0) }) else {
            return .standard
        }
        // Magnetic snapping applies only on drop. Preserve the exact fraction
        // when display scaling changes, even if it's now near a midpoint.
        if saved.contains(0) || saved.contains(1) { return Self(x: saved[0], y: saved[1]) }
        // Migrate older free-grid positions onto the nearest edge.
        return nearest(to: CGPoint(x: area.minX + saved[0] * area.width,
                                   y: area.minY + saved[1] * area.height), in: area)
    }

    static func nearest(to cursor: CGPoint, in area: CGRect, magnetic: Bool = true) -> Self {
        guard area.width > 0, area.height > 0 else { return .standard }
        func snapped(_ position: CGFloat, length: CGFloat) -> CGFloat {
            let radius = magnetic ? min(40, length / 8) : 0
            if position <= radius { return 0 }
            if position >= length - radius { return 1 }
            if abs(position - length / 2) <= radius { return 0.5 }
            return position / length
        }
        let dx = min(area.width, max(0, cursor.x - area.minX))
        let dy = min(area.height, max(0, cursor.y - area.minY))
        if min(dx, area.width - dx) < min(dy, area.height - dy) {
            return Self(x: dx < area.width / 2 ? 0 : 1, y: snapped(dy, length: area.height))
        }
        return Self(x: snapped(dx, length: area.width), y: dy < area.height / 2 ? 0 : 1)
    }

    func frame(in area: CGRect, active: Bool) -> CGRect {
        let length: CGFloat = active ? 108 : 52
        let thickness: CGFloat = active ? 36 : 19
        return frame(in: area, size: CGSize(width: vertical ? thickness : length,
                                            height: vertical ? length : thickness))
    }

    /// Pins any size to the same point on the edge.
    func frame(in area: CGRect, size: CGSize) -> CGRect {
        let width = min(area.width, size.width)
        let height = min(area.height, size.height)
        func offset(_ span: CGFloat, _ size: CGFloat, _ fraction: CGFloat) -> CGFloat {
            let margin = min(Self.margin, (span - size) / 2)
            return min(span - size - margin, max(margin, span * fraction - size / 2))
        }
        return CGRect(x: area.minX + offset(area.width, width, x),
                      y: area.minY + offset(area.height, height, y),
                      width: width, height: height)
    }
}
