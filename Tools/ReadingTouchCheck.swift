// xcrun swiftc -swift-version 6 Phone/ReadingTouch.swift Tools/ReadingTouchCheck.swift -o .build/reading-touch-check
import Foundation

@main struct ReadingTouchCheck {
    static func main() {
        var touch = ReadingTouch.Gesture()
        let start = CGPoint(x: 160, y: 420)
        let half = CGPoint(x: 144, y: 374)
        let top = CGPoint(x: 112, y: 328)
        func begin() {
            precondition(touch.begin(at: start, mode: .idle) == [.began(start)])
        }

        // A stray tap paints feedback but a late timer cannot start sharing.
        precondition(touch.begin(at: start, mode: .disabled).isEmpty)
        begin()
        precondition(touch.advance(to: start, ended: true) == [.ended])
        precondition(touch.hold().isEmpty)

        begin()
        precondition(touch.hold() == [.hold])
        precondition(touch.hold().isEmpty)
        precondition(touch.advance(to: half) == [.moved(half, progress: 0.5)])
        precondition(touch.advance(to: start) == [.moved(start, progress: 0)])
        precondition(touch.advance(to: half, ended: true) == [.ended])

        begin()
        precondition(touch.hold() == [.hold])
        precondition(touch.advance(to: top) == [.moved(top, progress: 1), .locked])
        precondition(touch.advance(to: start, ended: true).isEmpty)
        precondition(touch.begin(at: half, mode: .locked) == [.stop])
        precondition(touch.advance(to: half, ended: true).isEmpty)

        // A quick flick may only clear the threshold on its terminal sample.
        begin()
        precondition(touch.advance(to: top, ended: true) == [.hold, .moved(top, progress: 1), .locked])
        precondition(touch.hold().isEmpty && touch.cancel().isEmpty)

        let high = CGPoint(x: 70, y: 65)
        let edge = CGPoint(x: 80, y: 20)
        precondition(touch.begin(at: high, mode: .idle) == [.began(high)])
        precondition(touch.advance(to: edge) == [.hold, .moved(edge, progress: 1), .locked])

        for point in [CGPoint(x: 380, y: 301), CGPoint(x: 160, y: 500)] {
            begin()
            precondition(touch.advance(to: point) == [.moved(point, progress: 0)])
            precondition(touch.cancel() == [.cancelled])
            precondition(touch.hold().isEmpty)
        }
        begin()
        precondition(touch.hold() == [.hold])
        precondition(touch.begin(at: top, mode: .holding) == [.cancelled])
        precondition(touch.cancel().isEmpty && touch.advance(to: top, ended: true).isEmpty)
        print("Contact, hold, lock, release, tap, high starts and interruptions passed.")
    }
}
