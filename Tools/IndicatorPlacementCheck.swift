// xcrun swiftc -swift-version 6 Mac/IndicatorPlacement.swift Tools/IndicatorPlacementCheck.swift -o .build/indicator-check
import CoreGraphics
import Foundation

@main struct IndicatorPlacementCheck {
    static func main() {
        let displays = [
            CGRect(x: 0, y: 73, width: 1728, height: 1009),
            CGRect(x: -2233, y: -142, width: 2211, height: 1308),
            CGRect(x: 1728, y: 200, width: 980, height: 1780),
            CGRect(x: 0, y: 0, width: 1560.5, height: 994.5)
        ]
        for area in displays {
            let safe = area.insetBy(dx: 8, dy: 8)
            let precise = CGPoint(x: area.midX + 12, y: area.minY)
            let unsnapped = IndicatorPlacement.nearest(to: precise, in: area, magnetic: false)
            precondition(abs(unsnapped.frame(in: area, active: false).midX - precise.x) < 0.001)
            precondition(IndicatorPlacement.restore(unsnapped.savedPosition, in: area) == unsnapped)
            func drop(_ x: CGFloat, _ y: CGFloat) -> IndicatorPlacement {
                .nearest(to: CGPoint(x: area.minX + x, y: area.minY + y), in: area)
            }
            // Original corner and midpoint defaults remain valid on every screen.
            for x in [0, 0.5, 1] {
                for y in [0, 0.5, 1] where x != 0.5 || y != 0.5 {
                    let anchor = IndicatorPlacement.restore([x, y], in: area)
                    precondition(anchor.savedPosition == [x, y] && anchor.vertical == (y == 0.5))
                    let near = drop(area.width * x + (x == 1 ? -25 : 25),
                                    area.height * y + (y == 1 ? -25 : 25))
                    precondition(near == anchor)
                    for active in [false, true] {
                        let frame = anchor.frame(in: area, active: active)
                        let length: CGFloat = active ? 108 : 52
                        let thickness: CGFloat = active ? 36 : 19
                        precondition(frame.width == (anchor.vertical ? thickness : length))
                        precondition(frame.height == (anchor.vertical ? length : thickness))
                        precondition(safe.contains(frame))
                        precondition(frame.minX + x * frame.width == safe.minX + x * safe.width)
                        precondition(frame.minY + y * frame.height == safe.minY + y * safe.height)
                    }
                }
            }
            // Drop inside and outside each edge. Expansion must not shift
            // the center along the edge unless the pill would hit a corner.
            for vertical in [false, true] {
                let span = vertical ? area.height : area.width
                for t in stride(from: 0.0, through: span, by: 1.25) {
                    for inset in [-20.0, 20.0] {
                        for high in [false, true] {
                            let across = high ? (vertical ? area.width : area.height) - inset : inset
                            let point = vertical ? drop(across, t) : drop(t, across)
                            let saved = point.savedPosition
                            precondition(saved.contains(0) || saved.contains(1))
                            precondition(IndicatorPlacement.restore(saved, in: displays[2]) == point)
                            for active in [false, true] {
                                let frame = point.frame(in: area, active: active)
                                precondition(safe.contains(frame))
                                if t <= 40 || t >= span - 40 {
                                    precondition(!point.vertical && !saved.contains(0.5))
                                } else {
                                    precondition(point.vertical == vertical)
                                    let center = vertical ? frame.midY - area.minY : frame.midX - area.minX
                                    let minCenter = active ? 62.0 : 34.0
                                    let expected = abs(t - span / 2) <= 40 ? span / 2 : min(span - minCenter, max(minCenter, t))
                                    precondition(abs(center - expected) < 0.0001)
                                }
                            }
                        }
                    }
                }
            }
            for saved in [nil, [], [0.5], [0, -1], [.nan, 0]] as [[Double]?] {
                precondition(IndicatorPlacement.restore(saved, in: area) == .bottomRight)
            }
            // Off-edge preferences from the previous free grid migrate in points.
            let middle = IndicatorPlacement.restore([0.5, 0.5], in: area)
            precondition(middle.vertical == (area.width < area.height))
            precondition(IndicatorPlacement.restore([0.49, 0.94], in: area).savedPosition == [0.5, 1])
            precondition(IndicatorPlacement.restore([0.02, 0.51], in: area).savedPosition == [0, 0.5])
        }
        print("Continuous edge placement, magnets, inward growth and display restoration passed.")
    }
}
