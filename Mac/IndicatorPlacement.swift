import CoreGraphics
import Foundation

struct IndicatorPlacement: Equatable {
    // AppKit coordinates start at the lower left. One fraction is always
    // zero or one. A corner belongs to the horizontal edge.
    private let x, y: CGFloat
    static let bottomRight = Self(x: 1, y: 0)

    var vertical: Bool { y > 0 && y < 1 }
    var savedPosition: [Double] { [x, y] }

    static func restore(_ saved: [Double]?, in area: CGRect) -> Self {
        guard let saved, saved.count == 2, saved.allSatisfy({ (0...1).contains($0) }) else {
            return .bottomRight
        }
        // Magnetic snapping applies only on drop. Preserve the exact fraction
        // when display scaling changes, even if it's now near a midpoint.
        if saved.contains(0) || saved.contains(1) { return Self(x: saved[0], y: saved[1]) }
        // Migrate older free-grid positions onto the nearest edge.
        return nearest(to: CGPoint(x: area.minX + saved[0] * area.width,
                                   y: area.minY + saved[1] * area.height), in: area)
    }

    static func nearest(to cursor: CGPoint, in area: CGRect, magnetic: Bool = true) -> Self {
        guard area.width > 0, area.height > 0 else { return .bottomRight }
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
        let width = min(area.width, vertical ? thickness : length)
        let height = min(area.height, vertical ? length : thickness)
        func offset(_ span: CGFloat, _ size: CGFloat, _ fraction: CGFloat) -> CGFloat {
            let margin = min(8, (span - size) / 2)
            return min(span - size - margin, max(margin, span * fraction - size / 2))
        }
        return CGRect(x: area.minX + offset(area.width, width, x),
                      y: area.minY + offset(area.height, height, y),
                      width: width, height: height)
    }
}
