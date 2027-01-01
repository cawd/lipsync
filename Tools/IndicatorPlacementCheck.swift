// xcrun swiftc -swift-version 6 Mac/IndicatorPlacement.swift Mac/IndicatorPresence.swift Tools/IndicatorPlacementCheck.swift -o .build/indicator-check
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
                precondition(IndicatorPlacement.restore(saved, in: area) == .standard)
            }
            let home = IndicatorPlacement.restore(nil, in: area)
            let resting = home.frame(in: area, active: true)
            precondition(home.vertical && home.outward == CGVector(dx: 1, dy: 0))
            precondition(abs(resting.midY - area.midY) < 0.001 && abs(resting.maxX - (area.maxX - 8)) < 0.001)
            precondition(IndicatorPlacement.restore(IndicatorPlacement.migrate([1, 0]), in: area) == home)
            precondition(IndicatorPlacement.restore(IndicatorPlacement.migrate([0, 0.3]), in: area).savedPosition == [0, 0.3])
            precondition(IndicatorPlacement.restore([1, 0], in: area).savedPosition == [1, 0])
            // Off-edge preferences from the previous free grid migrate in points.
            let middle = IndicatorPlacement.restore([0.5, 0.5], in: area)
            precondition(middle.vertical == (area.width < area.height))
            precondition(IndicatorPlacement.restore([0.49, 0.94], in: area).savedPosition == [0.5, 1])
            precondition(IndicatorPlacement.restore([0.02, 0.51], in: area).savedPosition == [0, 0.5])
        }
        checkPresence()
        for area in displays { checkMotion(in: area) }
        print("Continuous edge placement, magnets, inward growth, display restoration, visibility and motion passed.")
    }

    static func checkPresence() {
        let hint = IndicatorNotice(text: "No words recognized.", kind: .hint)
        let problem = IndicatorNotice(text: "The cursor moved. Text stayed in LipSync.", kind: .problem)
        precondition(hint.lifetime >= 2 && hint.lifetime < problem.lifetime && problem.lifetime <= 6)
        var p = IndicatorPresence()
        precondition(p.mode == .hidden && p.expiry == nil)
        p.setReading(true)
        p.post(hint, at: 0)
        precondition(p.mode == .reading && p.notice == nil)
        p.setReading(false)
        precondition(p.mode == .hidden)

        // A notice leaves on its own, waits under the pointer and yields to a reading.
        p.post(hint, at: 10)
        precondition(p.mode == .notice(hint) && p.expiry == 10 + hint.lifetime)
        p.tick(at: 11)
        precondition(p.mode == .notice(hint))
        p.tick(at: 10 + hint.lifetime)
        precondition(p.mode == .hidden)
        p.post(problem, at: 20)
        p.post(hint, at: 20)
        precondition(p.mode == .notice(problem))
        p.hold(true, at: 21)
        p.tick(at: 100)
        precondition(p.mode == .notice(problem) && p.expiry == nil)
        p.hold(false, at: 100)
        p.tick(at: 100 + IndicatorPresence.resumeGrace)
        precondition(p.mode == .hidden)
        p.post(hint, at: 200)
        p.setReading(true)
        p.setReading(false)
        precondition(p.mode == .hidden)

        // The prompt outranks a notice, which gets its full time afterwards.
        p.post(problem, at: 300)
        p.setLearning(true, at: 300)
        p.tick(at: 400)
        precondition(p.mode == .learning)
        p.setLearning(false, at: 400)
        precondition(p.mode == .notice(problem) && p.expiry == 400 + problem.lifetime)
        p.clearNotice()
        p.setLearning(true, at: 500)
        p.setReading(true)
        p.setLearning(false, at: 501)
        precondition(p.mode == .reading)
        p.setReading(false)

        // A shortcut without a face shows briefly and yields to everything else.
        precondition(p.seek(at: 600) && p.mode == .seeking && p.expiry == 600 + IndicatorPresence.seekTime)
        p.hold(true, at: 600)
        p.tick(at: 600 + IndicatorPresence.seekTime)
        precondition(p.mode == .hidden)
        p.hold(false, at: 603)
        precondition(p.seek(at: 610))
        p.found(at: 610.5)
        precondition(p.expiry == 610.5 + IndicatorPresence.foundTime)
        p.setReading(true)
        precondition(p.mode == .reading && !p.seek(at: 611))
        p.setReading(false)
        precondition(p.mode == .hidden)
        precondition(p.seek(at: 620))
        p.post(problem, at: 620)
        precondition(p.mode == .notice(problem) && !p.seek(at: 621))
        p.clearNotice()
        precondition(p.seek(at: 630))
        p.setLearning(true, at: 630)
        precondition(!p.seek(at: 631))
        p.setLearning(false, at: 631)
        precondition(p.mode == .hidden)
        p.enabled = false
        precondition(p.mode == .hidden && !p.seek(at: 640))
    }

    static func checkMotion(in area: CGRect) {
        let notice = IndicatorMode.notice(IndicatorNotice(text: "No words recognized.", kind: .hint))
        let size = CGSize(width: 220, height: 40)
        for saved in [[1, 0.5], [0, 0.3], [0.5, 0], [1, 0], [0.2, 1]] {
            let placement = IndicatorPlacement.restore(saved, in: area)
            var m = IndicatorMotion()
            m.place(placement, in: area)
            precondition(m.isHidden && m.isSettled && m.frame.opacity == 0)
            func rest(_ mode: IndicatorMode) -> CGRect { m.box(for: mode).insetBy(dx: 2, dy: 2) }
            func settle(_ m: inout IndicatorMotion) {
                var last = m.frame
                for _ in 0..<240 where !m.isSettled {
                    m.advance(1.0 / 120)
                    let f = m.frame
                    if !m.isHidden {
                        precondition(m.canvas.contains(f.rect), "\(f.rect) outside \(m.canvas)")
                        precondition(abs(f.opacity - last.opacity) < 0.25)
                        precondition(abs(f.rect.width - last.rect.width) < 30 && abs(f.rect.height - last.rect.height) < 30)
                    }
                    last = f
                }
                precondition(m.isSettled)
            }
            m.show(.reading)
            m.advance(0.05)
            let early = m.frame
            let full = rest(.reading)
            precondition(early.opacity > 0 && early.rect.width < full.width && early.rect.height < full.height)
            // It comes out of its edge.
            let out = placement.outward
            func outer(_ r: CGRect) -> CGFloat { out.dx != 0 ? (out.dx > 0 ? r.maxX : -r.minX) : (out.dy > 0 ? r.maxY : -r.minY) }
            precondition(outer(early.rect) > outer(full))
            settle(&m)
            precondition(m.frame.rect == full && m.frame.opacity == 1 && m.frame.swarm == 1 && m.frame.bar == 0)

            m.setLost(true)
            m.advance(0.15)
            precondition(m.isLost && m.frame.lost > 0.1 && m.frame.lost < 0.9)
            settle(&m)
            precondition(m.frame.lost == 1)
            m.setLost(false)
            settle(&m)
            precondition(m.frame.lost == 0)

            m.show(.learning)
            settle(&m)
            precondition(m.frame.rect == m.anchor.insetBy(dx: 2, dy: 2) && m.frame.bar == 1 && m.frame.swarm == 0)
            m.show(.hidden, after: IndicatorTiming.handoff)
            m.advance(IndicatorTiming.handoff / 2)
            precondition(m.frame.opacity == 1 && m.target == .hidden && !m.isSettled)
            // A new reading during the handoff keeps the pill.
            m.show(.reading)
            precondition(m.target == .reading)
            settle(&m)
            m.show(.hidden)
            m.advance(0.08)
            precondition(m.frame.opacity > 0 && !m.isHidden)
            m.show(notice, notice: size)
            settle(&m)
            precondition(m.frame.rect == rest(notice) && m.frame.text == 1 && m.frame.radius == IndicatorMotion.noticeRadius)
            m.show(.hidden, after: IndicatorTiming.handoff)
            settle(&m)
            precondition(m.isHidden && m.frame.opacity == 0)

            m.show(.seeking)
            m.setLost(true)
            precondition(m.frame.lost == 1)
            settle(&m)
            precondition(m.frame.rect == full && m.frame.swarm == 1)
            m.show(.hidden)
            settle(&m)

            // Reduce Motion fades in place.
            m.reduceMotion = true
            m.show(.reading)
            m.advance(0.09)
            precondition(m.frame.rect == full && abs(m.frame.opacity - 0.5) < 0.01)
            settle(&m)
            m.show(.learning)
            precondition(m.frame.rect == rest(.learning))
            settle(&m)
            m.show(.hidden, after: IndicatorTiming.handoff)
            m.advance(0.09)
            precondition(m.frame.rect == rest(.learning) && m.frame.opacity < 1)
            settle(&m)
            precondition(m.isHidden)
        }
    }
}
