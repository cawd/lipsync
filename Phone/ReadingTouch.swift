import CoreGraphics

struct ReadingTouch {
    enum Mode: Equatable { case idle, holding, locked, disabled }
    enum Event: Equatable {
        case began(CGPoint)
        case hold
        case moved(CGPoint, progress: CGFloat)
        case locked, ended, stop, cancelled
    }

    let mode: Mode
    let onEvent: @MainActor (Event) -> Void

    // One contact owns the whole gesture. Committing a lock consumes it,
    // so the lift cannot double as a stop, even before SwiftUI updates.
    struct Gesture {
        private var origin: CGPoint?
        private var didHold = false
        var active: Bool { origin != nil }

        mutating func begin(at point: CGPoint, mode: Mode) -> [Event] {
            if active { return cancel() }
            if mode == .locked { return [.stop] }
            guard mode == .idle else { return [] }
            origin = point
            didHold = false
            return [.began(point)]
        }

        mutating func hold() -> [Event] {
            guard active, !didHold else { return [] }
            didHold = true
            return [.hold]
        }

        mutating func advance(to point: CGPoint, ended: Bool = false) -> [Event] {
            guard let origin else { return [] }
            // A thumb naturally travels in an arc. Allow that drift, then
            // progressively discount sideways movement. Shorten high starts.
            let up = origin.y - point.y
            let sideways = abs(point.x - origin.x)
            let travel = up - max(0, sideways - 0.7 * up)
            let distance = min(92, max(30, origin.y * 0.65))
            if travel >= distance {
                let start = hold()
                self.origin = nil
                return start + [.moved(point, progress: 1), .locked]
            }
            if ended {
                self.origin = nil
                return [.ended]
            }
            return [.moved(point, progress: max(0, travel / distance))]
        }

        mutating func cancel() -> [Event] {
            guard active else { return [] }
            origin = nil
            return [.cancelled]
        }
    }
}

#if canImport(UIKit)
import SwiftUI
import UIKit

extension ReadingTouch: UIViewRepresentable {
    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.onEvent = onEvent
        view.mode = mode
    }

    final class Surface: UIView {
        var onEvent: @MainActor (Event) -> Void = { _ in }
        var mode: Mode = .disabled {
            didSet {
                if oldValue != mode && mode != .holding {
                    gesture = Gesture()
                    dwell?.cancel()
                }
            }
        }
        private var gesture = Gesture()
        private var dwell: Task<Void, Never>?
        private var startSize = CGSize.zero

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard touches.count == 1, event?.touches(for: self)?.count == 1, let touch = touches.first else {
                emit(gesture.cancel())
                return
            }
            startSize = bounds.size
            emit(gesture.begin(at: touch.location(in: self), mode: mode))
            guard gesture.active else { return }
            // Show contact immediately, but a stray tap never shares images.
            dwell = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                emit(gesture.hold())
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let touch = touches.first { emit(gesture.advance(to: touch.location(in: self))) }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            // A fast flick can cross the lock threshold on its last sample.
            if let touch = touches.first { emit(gesture.advance(to: touch.location(in: self), ended: true)) }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            emit(gesture.cancel())
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // A rotation changes the coordinate space under a stationary finger.
            if bounds.size != startSize { interrupt() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { interrupt() }
        }

        private func interrupt() {
            guard gesture.active else { return }
            dwell?.cancel()
            let events = gesture.cancel()
            // Avoid mutating the SwiftUI hierarchy from its own layout pass.
            Task { @MainActor [onEvent] in events.forEach(onEvent) }
        }

        private func emit(_ events: [Event]) {
            if !gesture.active { dwell?.cancel() }
            events.forEach(onEvent)
        }
    }
}
#endif
