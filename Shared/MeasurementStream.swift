#if os(macOS)
import Darwin
import Foundation
import Synchronization

/// Optional local JSON Lines output. Keep file I/O and mesh reconstruction
/// off the UI and USB queues. A slow reader gets the newest frame and any
/// intervening loss, without allowing a backlog of facial snapshots.
final class MeasurementStream: Sendable {
    private struct Pending {
        var loss: FaceFrame?
        var latest: FaceFrame?
        var running = false
        var closed = false
    }

    private let queue = DispatchQueue(label: "LipSync.measurements", qos: .utility)
    private let pending = Mutex(Pending())
    private let includeMesh: Bool
    private let write: @Sendable (Data) throws -> Void

    static func requested(arguments: [String] = CommandLine.arguments) -> MeasurementStream? {
        guard arguments.contains("--measurements") else { return nil }
        // A consumer such as head(1) can exit while the viewer keeps running.
        signal(SIGPIPE, SIG_IGN)
        return MeasurementStream(includeMesh: arguments.contains("--include-mesh")) {
            try FileHandle.standardOutput.write(contentsOf: $0)
        }
    }

    init(includeMesh: Bool, write: @escaping @Sendable (Data) throws -> Void) {
        self.includeMesh = includeMesh
        self.write = write
    }

    func submit(_ frame: FaceFrame) {
        let start = pending.withLock { state in
            guard !state.closed else { return false }
            if frame.isTracked {
                state.latest = frame
            } else {
                state.loss = frame
                state.latest = nil
            }
            if state.running { return false }
            state.running = true
            return true
        }
        if start { queue.async { [self] in drain() } }
    }

    private func take() -> FaceFrame? {
        pending.withLock { state in
            if let loss = state.loss {
                state.loss = nil
                return loss
            }
            if let frame = state.latest {
                state.latest = nil
                return frame
            }
            state.running = false
            return nil
        }
    }

    private func drain() {
        let encoder = JSONEncoder()
        do {
            while let frame = take() {
                try autoreleasepool {
                    let cavity = layout.withLock { $0.forFrame(frame) }
                    let snapshot = FaceMeasurements(frame, includeMesh: includeMesh, layout: cavity)
                    var data = try encoder.encode(snapshot)
                    data.append(10)
                    try write(data)
                }
            }
        } catch {
            pending.withLock { $0 = Pending(closed: true) }
        }
    }

    private let layout = Mutex(Layout())

    private struct Layout {
        var indices = [UInt16]()
        var generation: Float?
        var cavity = MouthCavity()

        mutating func forFrame(_ frame: FaceFrame) -> MouthCavity {
            if indices != frame.indices || generation != frame.signal("fitGeneration") {
                indices = frame.indices
                generation = frame.signal("fitGeneration")
                cavity = MouthCavity(frame: frame)
            }
            return cavity
        }
    }
}
#endif
