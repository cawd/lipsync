import Foundation
import CryptoKit

/// Synthetic geometry and tagged crops only. No camera or permissions.
@main
struct CaptureChecks {
    static func main() async throws {
        try checkPractice()
        try checkPracticeMetadata()
        try checkSmoothedRelease()
        try checkHold()
        try checkFrameRate()
        try checkReleaseSlots()
        try checkStationaryHold()
        try checkStalledCamera()
        checkContinuity()
        let camera = MacCamera()
        camera.cancel()
        let tracking = await camera.tracking()
        let snapshot = await camera.snapshot()
        precondition(tracking == nil && snapshot == nil)
        do {
            _ = try await camera.finish()
            fatalError("An idle camera returned a clip")
        } catch is CancellationError {}
        print("Capture checks passed")
    }

    static func checkPractice() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try PracticeStore(root: scratch, file: URL(fileURLWithPath: "LipSyncMac/PracticePrompts.txt"))
        precondition(store.sessions.map(\.count) == [71, 71, 40, 40])
        let plane = (0..<(96 * 96)).map { UInt8($0 % 96 + $0 / 96) }
        plane.withUnsafeBufferPointer { plane in
            func sample(_ side: Int) -> Data {
                MouthCropper.sample(plane.baseAddress!, width: 96, height: 96, stride: 96,
                                    center: CGPoint(x: 47.5, y: 47.5), dx: 1, dy: 0, side: side)
            }
            let padded = sample(128)
            precondition(padded.first == 0 && padded.last == 190)
            precondition(MouthCropper.centerCrop(padded) == sample(88))
        }
        var wide = Data(repeating: 11, count: 128 * 128)
        wide[20 * 128 + 20] = 80
        wide[107 * 128 + 107] = 200
        let native = MouthCropper.centerCrop(wide)
        precondition(native.count == 88 * 88 && native.first == 80 && native.last == 200)
        let landmarks = MouthCropper.WideFrame.Landmarks(center: .zero, leftEye: .zero, rightEye: .zero,
            nose: nil, lips: [], size: .zero, dx: 1, dy: 0)
        let frames = (0..<20).map { MacCamera.Observation(time: Double($0) / 25,
            frame: .init(pixels: wide, landmarks: landmarks)) }
        let take = MacCamera.Attempt(observations: frames, limitedRange: false,
            clip: MouthClip(frames: Array(repeating: native, count: 20)), issue: nil)
        try store.save(.init(observations: [], limitedRange: false, clip: nil, issue: "No face"),
                       session: 0, index: 0)
        precondition(store.completed(0) == 0)
        for session in [0, 2] {
            try store.save(take, session: session, index: 0)
            precondition(store.completed(session) == 1)
            let reopened = try PracticeStore(root: scratch, file: URL(fileURLWithPath: "LipSyncMac/PracticePrompts.txt"))
            precondition(reopened.completed(session) == 1)
            do {
                try reopened.save(take, session: session, index: 0)
                fatalError("A repeated save must never overwrite a completed take")
            } catch is CocoaError {}
            let dir = store.folder(session).appendingPathComponent("take-0")
            let data = try Data(contentsOf: dir.appendingPathComponent("metadata.json"))
            let row = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition(row["split"] as? String == (session == 0 ? "train" : "evaluation"))
            let wideBytes = try Data(contentsOf: dir.appendingPathComponent("wide.gray"))
            let bytes = try Data(contentsOf: dir.appendingPathComponent("native.gray"))
            precondition(wideBytes.count == 20 * 128 * 128 && bytes.count == 20 * 88 * 88)
            try store.setAside(session: session, index: 0)
            precondition(store.completed(session) == 0)
        }
    }

    static func checkPracticeMetadata() throws {
        typealias Landmarks = MouthCropper.WideFrame.Landmarks
        let old = Data(#"{"center":[100,105],"leftEye":[75,65],"rightEye":[130,65],"lips":[[93,104],[107,106]],"size":[320,240],"dx":1,"dy":0}"#.utf8)
        var marks = try JSONDecoder().decode(Landmarks.self, from: old)
        precondition(marks.eyeCorners == nil && marks.faceMean == nil)
        let points = [65, 85, 120, 140].map { CGPoint(x: $0, y: 65) }
        marks.eyeCorners = points
        marks.faceMean = CGPoint(x: 103, y: 84)
        let data = try JSONEncoder().encode(marks)
        let reloaded = try JSONDecoder().decode(Landmarks.self, from: data)
        precondition(reloaded.eyeCorners == points && reloaded.faceMean == marks.faceMean)
        precondition(reloaded.center == marks.center && reloaded.lips == marks.lips)
    }

    static func geometry(_ i: Int) -> MouthCropper.Geometry {
        // Constant scale/rotation plus whole-head translation, with lip jitter.
        let tx = CGFloat(i) * 0.75, ty = CGFloat(i % 5)
        let corners = MouthCropper.Geometry.reference.map { p in
            CGPoint(x: p.x * 1.1 - p.y * 0.1 + tx + 38, y: p.y * 1.1 + p.x * 0.1 + ty + 6)
        }
        return MouthCropper.Geometry(stable: corners,
            lips: CGPoint(x: 165 + tx + CGFloat(i % 3) * 4, y: 192 + ty - CGFloat(i % 4) * 2),
            face: CGPoint(x: 155 + tx, y: 145 + ty))
    }

    static func checkSmoothedRelease() throws {
        let plane = (0..<(320*272)).map { UInt8(truncatingIfNeeded: ($0*17) ^ ($0>>4)) }
        var live = HoldFrames(), smooth = HoldFrames(smoothing: true)
        var fallback = HoldFrames(smoothing: true), limited = HoldFrames(smoothing: true, limitedRange: true)
        var rolling = SmoothWindow(limitedRange: false)
        let start = ContinuousClock.now
        // An isolated startup detection is dropped before smoothing.
        smooth.capture(at: -1, deliveredAt: start.advanced(by: .seconds(-1))) { (Data([99]), nil) }
        for i in 0..<25 {
            let geometry = geometry(i)
            let patch = plane.withUnsafeBufferPointer { raw in
                MouthCropper.Patch(raw.baseAddress!, width: 320, height: 272, stride: 320, geometry: geometry)!
            }
            let pixels = Data(repeating: UInt8(i), count: 88 * 88)
            let time = Double(i + (i >= 9 ? 1 : 0)) / 25
            let delivered = start.advanced(by: .seconds(time))
            live.capture(at: time, deliveredAt: delivered) { (pixels, nil) }
            smooth.capture(at: time, deliveredAt: delivered) { (pixels, patch) }
            var expanded = pixels
            HoldFrames.expand(&expanded)
            limited.capture(at: time, deliveredAt: delivered) { (expanded, patch) }
            fallback.capture(at: time, deliveredAt: delivered) { (pixels, i == 11 ? nil : patch) }
            _ = rolling.append((pixels, patch))
            precondition(rolling.pendingCount == min(6, i + 1))
            if i >= 5 {
                let snapshot = try smooth.finish()
                let original = try live.finish()
                precondition(snapshot == original)
            }
        }
        let native = try live.finish()
        let release = start.advanced(by: .seconds(1))
        for hold in [live, fallback] {
            let clips = try hold.release(at: release)
            precondition(!hold.smoothing && clips.recognition.frames == native && clips.native.frames == native)
        }
        let clips = try smooth.release(at: release)
        var final = clips.recognition.frames
        precondition(final != native && clips.native.frames == native)
        let studio = try limited.release(at: release)
        precondition(final.count == 26 && final[8] == final[9])
        let miss = release.advanced(by: .milliseconds(40))
        // A patch near the image boundary can fail only when the final tail
        // renders. Both clips must then contain the entire native sequence.
        var edge = smooth
        let g = geometry(25)
        let nearEdge = MouthCropper.Geometry(stable: g.stable, lips: CGPoint(x: 5, y: g.lips.y), face: g.face)
        let patch = plane.withUnsafeBufferPointer {
            MouthCropper.Patch($0.baseAddress!, width: 320, height: 272, stride: 320, geometry: nearEdge)!
        }
        let last = Data(repeating: 25, count: MouthClip.frameSize)
        edge.capture(at: 1.04, deliveredAt: miss) { (last, patch) }
        precondition(edge.smoothing)
        let recovered = try edge.release(at: miss)
        precondition(recovered.recognition.frames == native + [last] && recovered.native.frames == native + [last])
        smooth.capture(at: 1.04, deliveredAt: miss) { nil }
        let trimmed = try smooth.release(at: miss)
        precondition(trimmed.recognition.frames == final && trimmed.native.frames == native)
        for (raw, expanded) in [(final, studio.recognition.frames), (native, studio.native.frames)] {
            precondition(raw.count == expanded.count)
            for (var frame, expected) in zip(raw, expanded) {
                HoldFrames.expand(&frame)
                precondition(frame == expected)
            }
        }
        final.remove(at: 9)
        // Generated with scripts/crop_replication.swift Landmarks.render
        // using the same synthetic geometry and 320 × 272 source planes.
        let digest = SHA256.hash(data: Data(final.joined())).map { String(format: "%02x", $0) }.joined()
        precondition(digest == "3417b52e4733df4605b9362c5d795af543f34001b925912a50ea162c19526881")
        let stillLive = try smooth.finish()
        precondition(stillLive == native)
        let lost = start.advanced(by: .milliseconds(1_700))
        smooth.capture(at: 1.7, deliveredAt: lost) { (Data([99]), nil) }
        do {
            _ = try smooth.release(at: lost)
            fatalError("Smoothing cannot hide a lost track")
        } catch FrameTimeline.Problem.trackingLost {}
    }

    static func checkHold() throws {
        var hold = HoldFrames()
        // Empty startup, one isolated detection and a delayed stable sequence.
        for i in 0..<12 { hold.append(at: Double(i) / 25) { nil } }
        hold.append(at: 1.0) { Data([99]) }
        for i in 0..<8 {
            hold.append(at: 1.5 + Double(i) / 25) { i == 3 ? nil : Data([UInt8(i)]) }
        }
        let initial = try hold.finish()
        precondition(initial.map { $0[0] } == [0, 1, 2, 2, 4, 5, 6, 7])
        for i in 8...12 { hold.append(at: 1.5 + Double(i) / 25) { nil } }
        let released = try hold.finish()
        precondition(released == initial, "Release must not extend the last lip pose")

        // A snapshot with missed frames cannot mutate an ongoing recording.
        hold.append(at: 1.5 + 13.0 / 25) { Data([13]) }
        let continued = try hold.finish()
        precondition(continued.count == 14 && continued.last == Data([13]))
        hold.append(at: 3.0) { Data([14]) }
        do {
            _ = try hold.finish()
            fatalError("Lost tracking must not be hidden by trimming the tail")
        } catch FrameTimeline.Problem.trackingLost {}
    }

    static func checkFrameRate() throws {
        var hold = HoldFrames()
        let start = ContinuousClock.now
        var requests = 0
        for i in 0..<480 {
            let time = Double(i) / 30
            hold.capture(at: time, deliveredAt: start.advanced(by: .seconds(time))) {
                requests += 1
                return (Data([UInt8(truncatingIfNeeded: i)]), nil)
            }
        }
        let frames = try hold.finish(releasedAt: start.advanced(by: .seconds(16)))
        precondition(frames.count == 375 && requests == 375)
    }

    static func checkReleaseSlots() throws {
        // Check after every callback, including the duplicate after a half-slot.
        let start = ContinuousClock.now
        for origin in [0.0, 123_456.0, 170_400.321, 9_999_999.402] {
            for fps in [25.0, 30.0, 30_000.0 / 1_001] {
                var hold = HoldFrames(), reference = FrameTimeline()
                for i in 0..<300 {
                    let time = origin + Double(i) / fps
                    let tag = Data([UInt8(truncatingIfNeeded: i)])
                    let delivered = start.advanced(by: .seconds(Double(i) / fps))
                    hold.capture(at: time, deliveredAt: delivered) { (tag, nil) }
                    reference.append(at: time) { tag }
                    guard i >= 10 else { continue }
                    let release = try hold.finish(releasedAt: delivered)
                    let expected = try reference.finish()
                    precondition(release == expected, "Lost a real crop at \(origin), \(fps) fps, callback \(i)")
                    if fps == 30 && i == 21 {
                        // 700 ms lies exactly halfway between slots 17 and 18.
                        precondition(release.count == 19 && release.last == tag)
                    }
                }
            }
        }
    }

    static func checkStationaryHold() throws {
        var hold = HoldFrames()
        let start = ContinuousClock.now
        let still = Data(repeating: 90, count: MouthClip.frameSize)
        for i in 0...21 {
            let time = Double(i) / 30
            hold.capture(at: 123_456 + time, deliveredAt: start.advanced(by: .seconds(time))) { (still, nil) }
        }
        let snapshot = try hold.finish()
        precondition(snapshot.count == 19 && snapshot.allSatisfy { $0 == still })
        for i in 19...23 {
            hold.capture(at: 123_456 + Double(i) / 25, deliveredAt: start.advanced(by: .milliseconds(40 * i))) { nil }
        }
        let release = try hold.finish(releasedAt: start.advanced(by: .milliseconds(920)))
        precondition(release == snapshot)
        let lost = start.advanced(by: .milliseconds(960))
        hold.capture(at: 123_456 + 24.0 / 25, deliveredAt: lost) { nil }
        do {
            _ = try hold.finish(releasedAt: lost)
            fatalError("Six trailing misses must still reject a silent hold")
        } catch FrameTimeline.Problem.trackingLost {}
    }

    static func checkStalledCamera() throws {
        // A camera that stops delivering entirely cannot advance the timeline.
        var hold = HoldFrames()
        let start = ContinuousClock.now.advanced(by: .seconds(-10))
        for i in 0...10 {
            let delivered = start.advanced(by: .milliseconds(40 * i))
            hold.capture(at: Double(i) / 25, deliveredAt: delivered) { (Data([90]), nil) }
        }
        let timely = try hold.finish(releasedAt: start.advanced(by: .milliseconds(649)))
        precondition(timely.count == 11, "Only delay before key-up counts")
        do {
            _ = try hold.finish(releasedAt: start.advanced(by: .milliseconds(650)))
            fatalError("A stalled camera returned a partial utterance")
        } catch FrameTimeline.Problem.trackingLost {}
    }

    static func checkContinuity() {
        let original = CGRect(x: 0.1, y: 0.4, width: 0.3, height: 0.35)
        let shifted = original.offsetBy(dx: 0.025, dy: -0.02)
        let bystander = CGRect(x: 0.55, y: 0.25, width: 0.4, height: 0.5)
        precondition(MouthCropper.faceIndex([shifted, bystander], following: nil) == 1)
        precondition(MouthCropper.faceIndex([shifted, bystander], following: original) == 0)
        precondition(MouthCropper.faceIndex([bystander, shifted], following: original) == 1)
        precondition(MouthCropper.faceIndex([bystander], following: original) == nil)
        let adjacent = bystander.offsetBy(dx: -0.18, dy: 0)
        precondition(adjacent.intersects(original))
        precondition(MouthCropper.faceIndex([adjacent], following: original) == nil)
        precondition(MouthCropper.faceIndex([], following: nil) == nil)
    }
}
