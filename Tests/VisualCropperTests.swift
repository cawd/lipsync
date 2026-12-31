import AVFoundation
import simd
import Testing
@testable import LipSyncCore

struct VisualCropperTests {
    @Test func samplesTwentyFiveDistinctExposuresPerSecondOnlyDuringAHold() {
        for fps in [25, 30, 60] {
            var cropper = VisualCropper()
            let t = 32_105.23475
            func due(_ id: UInt64?, _ time: Double) -> Bool {
                cropper.shouldSample(hold: id, at: time, cameraFPS: fps)
            }
            #expect(!due(nil, t))
            var samples = [Double]()
            for i in 0..<(3 * fps) {
                let time = t + Double(i) / Double(fps)
                if due(41, time) {
                    samples.append(time)
                    #expect(!due(41, time))
                }
            }
            #expect(samples.count == 75)
            for (i, time) in samples.enumerated() {
                #expect(abs(time - t - Double(i) / 25) <= 0.5 / Double(fps) + 1e-6)
            }
            // The next hold starts immediately even if the last slot just ran.
            #expect(due(42, t + 3))
            #expect(due(43, t + 3.001))
            #expect(!due(nil, t + 3.002))
            #expect(!due(43, .nan))
            #expect(due(43, t + 3.003))
        }
    }

    @Test func aMissedTickCannotCauseABurstOfDuplicateSamples() {
        var cropper = VisualCropper()
        // 60 Hz sensor, with one entire model slot missing.
        let selected = [0, 1, 2, 7, 8, 9, 10, 11, 12].filter {
            cropper.shouldSample(hold: 1, at: Double($0) / 60, cameraFPS: 60)
        }
        #expect(selected == [0, 2, 7, 10, 12])
    }

    private let width = 338, height = 336
    private let k = simd_float3x3([400,0,0], [0,400,0], [168,167,1])

    private func face() -> FaceFrame {
        var vertices = [SIMD3<Float>](repeating: .zero, count: TongueMesh.faceCount)
        vertices[0] = [-0.072,0.090,0]
        vertices[1] = [0.072,-0.090,0]
        vertices[24] = [0,-0.038,0]
        vertices[25] = vertices[24]
        var a = matrix_identity_float4x4, b = a
        a.columns.3 = [0.032,0.032,0,1]
        b.columns.3 = [-0.032,0.032,0,1]
        var shapes: [String: Float] = ["mouthClose":1, "mouthOccluded":1]
        EyePose.encode(left: a, right: b, into: &shapes)
        return FaceFrame(timestamp: 1.2, isTracked: true, pose: matrix_identity_float4x4,
                         shapes: shapes, vertices: vertices, indices: [])
    }

    private func image(width: Int = 338, height: Int = 336, limited: Bool = false,
                       value: (Int, Int) -> UInt8) throws -> CVPixelBuffer {
        let format = limited ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                             : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var result: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, width, height, format, nil, &result) == kCVReturnSuccess)
        let image = try #require(result)
        try #require(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(image, 0))
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        for row in 0..<height {
            for col in 0..<width {
                bytes[row * stride + col] = value(col - width / 2 + 1, row - height / 2 + 1)
            }
        }
        return image
    }

    private func sample(_ image: CVPixelBuffer, _ frame: FaceFrame,
                        angle: Float = 0, shift: Float = 0, yaw: Float = 0) -> Data? {
        let roll = simd_quatf(angle: angle, axis: [0,0,1])
        var transform = simd_float4x4(roll * simd_quatf(angle: yaw, axis: [0,1,0]))
        transform.columns.3 = [shift,0,-0.4,1]
        var cropper = VisualCropper()
        return cropper.pair(frame, image: image, transform: transform, intrinsics: k,
                            resolution: CGSize(width: width, height: height), calibration: nil)
    }

    @Test func unmirroredFaceThenClosedLipsUseIndependentScalesAndCommonExposure() throws {
        // One sensor pixel per mm. A gradient distinguishes all rotations,
        // left from right, and a 1.6× face box from the aligned mouth.
        for angle: Float in [0, .pi / 2, -.pi / 2, .pi, 0.3] {
            let source = try image { u, v in
                let x = Float(u) * cos(angle) - Float(v) * sin(angle)
                let y = Float(u) * sin(angle) + Float(v) * cos(angle)
                return UInt8(clamping: Int((128 + x * 0.5 + y * 0.2).rounded()))
            }
            let data = try #require(sample(source, face(), angle: angle))
            try #require(data.count == 2 * 88 * 88)
            for (row, col) in [(0,0), (20,74), (55,35), (87,87)] {
                let x = Float(col) - 43.5, y = Float(row) - 43.5
                let g = 0.5 * x + 0.2 * y
                let offset = 88 * row + col
                #expect(abs(Float(data[offset]) - (128 + 3 * (g - 0.35))) <= 1)
                #expect(abs(Float(data[88 * 88 + offset]) - (128 + 38 * 0.2 + (64 / 54.3) * g)) <= 1)
            }
        }
    }

    @Test func rgbOnlyUsesVisionCoordinatesOnTheSameExposure() throws {
        let source = try image { _, y in UInt8(clamping: 128 + y) }
        let view = FaceLandmarks.View(size: [338, 336], up: [0, -1])
        let box = CGRect(x: 79.0 / 338, y: 78.0 / 336, width: 180.0 / 338, height: 180.0 / 336)
        var cropper = VisualCropper()
        func sampleRGB(_ offset: CGFloat, _ time: Double) -> Data? {
            cropper.rgbSample(source, view: view, box: box,
                              a: CGPoint(x: 0.5 - 32.0/180, y: 0.5 + 32.0/180),
                              b: CGPoint(x: 0.5 + 32.0/180, y: 0.5 + 32.0/180),
                              lips: CGPoint(x: 0.5, y: 0.5 - offset/180), time: time)
        }
        let first = try #require(sampleRGB(38, 0))
        let next = try #require(sampleRGB(43, 0.04))
        #expect(first.prefix(88 * 88) == next.prefix(88 * 88))
        let center = 88 * 88 + 44 * 88 + 44
        #expect(abs(Int(first[center]) - 167) <= 1)
        #expect(Int(next[center]) - Int(first[center]) == 5)
        #expect(sampleRGB(-32, 0.08) == nil)
    }

    @Test func rejectsLostOrCroppedFacesAndHandlesLimitedRange() throws {
        let source = try image(limited: true) { x, _ in x < 0 ? 16 : 235 }
        let pair = try #require(sample(source, face()))
        #expect(pair[0] == 0 && pair[87] == 255)
        #expect(pair[88 * 88] == 0 && pair[88 * 88 + 87] == 255)
        #expect(sample(source, .absent(at: 1)) == nil)
        #expect(sample(source, face(), shift: 0.12) == nil)
        #expect(sample(source, face(), yaw: .pi / 3) == nil)
        #expect(sample(source, face(), shift: .nan) == nil)
        // A little lost context beyond the face can be edge-padded.
        #expect(sample(source, face(), shift: 0.06)?.count == 15_488)
        let noEyes = FaceFrame(timestamp: 0, isTracked: true, pose: matrix_identity_float4x4,
                               shapes: [:], vertices: face().vertices, indices: [])
        #expect(sample(source, noEyes) == nil)
        let unknown = FaceFrame(timestamp: 0, isTracked: true, pose: matrix_identity_float4x4,
                                shapes: face().shapes, vertices: Array(face().vertices.prefix(100)), indices: [])
        #expect(sample(source, unknown) == nil)
        var rgb: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &rgb) == kCVReturnSuccess)
        let unsupported = try #require(rgb)
        #expect(sample(unsupported, face()) == nil)
    }

    @Test func faceDownsampleSuppressesAliasingWithoutSofteningTheLips() throws {
        let pattern = try image { x, y in ((x + y) & 1) == 0 ? 0 : 255 }
        let pair = try #require(sample(pattern, face()))
        #expect(pair.prefix(88 * 88).allSatisfy { (127...128).contains($0) })
        let lip = pair.suffix(88 * 88)
        // Bilinear sampling at 64 / 54.3 px lands just off pixel centers.
        #expect(lip.min() == 8 && lip.max() == 246)
    }

    @Test func smoothingUsesTheCurrentLipCenterAndOnlyTheSameTrack() throws {
        let gradient = try image { x, _ in UInt8(clamping: 128 + x) }
        let first = face()
        var pose = matrix_identity_float4x4
        pose.columns.3.z = -0.4
        var cropper = VisualCropper()
        func pair(_ f: FaceFrame) -> Data? {
            cropper.pair(f, image: gradient, transform: pose, intrinsics: k,
                         resolution: CGSize(width: width, height: height), calibration: nil)
        }
        func moved(generation: Float?) -> FaceFrame {
            var shapes = first.shapes
            shapes["fitGeneration"] = generation
            var a = matrix_identity_float4x4, b = a
            a.columns.3 = [0.037,0.032,0,1]
            b.columns.3 = [-0.037,0.032,0,1]
            EyePose.encode(left: a, right: b, into: &shapes)
            var vertices = first.vertices
            vertices[24].x = 0.006
            vertices[25].x = 0.006
            return FaceFrame(timestamp: first.timestamp + 0.04, isTracked: true, pose: first.pose,
                             shapes: shapes, vertices: vertices, indices: [])
        }
        // The virtual 96-square lips use the current center, and the mean
        // inter-eye vector of the last two exposures as in MouthCropper.
        _ = try #require(pair(first))
        let next = try #require(pair(moved(generation: nil)))
        let start = 88 * 88 + 44 * 88
        #expect(next[start + 84] == UInt8((134 + 40.5 * 69 / 54.3).rounded()))
        var fresh = VisualCropper()
        let changed = moved(generation: 0.25)
        let actual = try #require(pair(changed))
        let expected = fresh.pair(changed, image: gradient, transform: pose, intrinsics: k,
                                  resolution: CGSize(width: width, height: height), calibration: nil)
        #expect(actual == expected)
    }

    #if !DEBUG
    /// Exercise an eight-second hold using a synthetic sensor buffer and
    /// changing poses. Excludes ARKit, mesh fitting, USB and model inference.
    @Test func twoHundredPairsAt1080p() throws {
        let image = try image(width: 1920, height: 1080) { x, y in
            UInt8(truncatingIfNeeded: (x / 2 + y / 3) ^ (y / 4))
        }
        let size = CGSize(width: 1920, height: 1080)
        let intrinsics = simd_float3x3([1400,0,0], [0,1400,0], [959,539,1])
        let model = face()
        var cropper = VisualCropper()
        var durations = [Double]()
        var distinct = Set<UInt8>()
        for tick in 0..<480 {
            let time = Double(tick) / 60
            guard cropper.shouldSample(hold: 1, at: time, cameraFPS: 60) else { continue }
            let t = Float(time)
            var pose = simd_float4x4(simd_quatf(angle: 0.2 * sin(t), axis: [0,0,1]))
            pose.columns.3 = [0.02 * cos(t), 0.005 * sin(t), -0.4, 1]
            let frame = FaceFrame(timestamp: time, isTracked: true, pose: pose, shapes: model.shapes,
                                  vertices: model.vertices, indices: [])
            let start = ContinuousClock.now
            let pair = cropper.pair(frame, image: image, transform: pose, intrinsics: intrinsics,
                                    resolution: size, calibration: nil)
            durations.append((start.duration(to: .now) / .milliseconds(1)))
            let bytes = try #require(pair)
            try #require(bytes.count == 15_488)
            distinct.insert(bytes[88 * 88 + 44 * 88 + 44])
        }
        try #require(durations.count == 200)
        #expect(distinct.count > 10)
        durations.sort()
        print(String(format: "200 synthetic 1080p crop pairs, total %.1f ms, median %.3f ms, p95 %.3f ms",
                     durations.reduce(0,+), durations[99], durations[189]))
    }
    #endif
}
