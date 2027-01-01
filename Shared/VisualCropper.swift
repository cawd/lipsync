#if os(iOS) || SWIFT_PACKAGE
import AVFoundation
import simd
import Vision

/// Queue-confined. Only sampled patches leave the AR camera callback.
struct VisualCropper {
    // Changing any of these constants needs a new capture format.
    private static let format = CaptureFormat.v1
    private static let side = format.side
    private var registration = SensorRegistration()
    private var previous: Alignment?
    private var rgbPrevious: Alignment?
    private var lastRGB: (time: Double, face: Patch, lip: Patch)?
    private var hold: UInt64?
    private var origin = 0.0
    private var lastSlot = -1.0

    /// Favor the exposure nearest each 40 ms tick. Keep the original capture
    /// time on the wire, even on a missed tick. Never manufacture a pair.
    mutating func shouldSample(hold id: UInt64?, at time: Double, cameraFPS: Int) -> Bool {
        guard let id else {
            if hold != nil { self = Self() }
            return false
        }
        guard time.isFinite, time >= 0, cameraFPS > 0 else { return false }
        if hold != id {
            self = Self()
            hold = id
            origin = time
        }
        let lead = min(0.020, 0.5 / Double(cameraFPS))
        let slot = floor((time - origin + lead + 0.000001) * Double(Self.format.framesPerSecond))
        guard slot > lastSlot else { return false }
        lastSlot = slot
        return true
    }

    /// Face then lips, one full-range grayscale byte per pixel. Both are
    /// sampled directly from plane zero at the central 88 of a virtual 96.
    mutating func pair(_ frame: FaceFrame, image: CVPixelBuffer, transform: simd_float4x4,
                       intrinsics: simd_float3x3, resolution: CGSize,
                       calibration: AVCameraCalibrationData?) -> Data? {
        guard CVPixelBufferGetPlaneCount(image) == 2 else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(image, 0)
        let height = CVPixelBufferGetHeightOfPlane(image, 0)
        guard let sensor = registration.projection(intrinsics: intrinsics, resolution: resolution,
                                                   calibration: calibration)?.resized(width: width, height: height),
              let crops = layout(frame, transform: transform, sensor: sensor) else { return nil }
        guard let data = sample(image, face: crops.face, lip: crops.lip) else { return nil }
        previous = crops.alignment
        return data
    }

    private func sample(_ image: CVPixelBuffer, face: Patch, lip: Patch) -> Data? {
        let format = CVPixelBufferGetPixelFormatType(image)
        let limited = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard limited || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(image) == 2 else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(image, 0)
        let height = CVPixelBufferGetHeightOfPlane(image, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        guard width >= 2, height >= 2, stride >= width,
              lip.fits(width: width, height: height),
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        var bytes = Data(count: Self.format.sampleBytes)
        bytes.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            face.sample(y, width: width, height: height, stride: stride, into: out, face: true)
            lip.sample(y, width: width, height: height, stride: stride, into: out, face: false)
            if limited {
                for i in out.indices { out[i] = UInt8(clamping: ((Int(out[i]) - 16) * 255 + 109) / 219) }
            }
        }
        return bytes
    }

    private struct Alignment {
        let time: Double
        let generation: Float?
        let eyeAxis: SIMD2<Float>
        let relativeBox: SIMD3<Float>
    }

    private func layout(_ frame: FaceFrame, transform: simd_float4x4,
                        sensor: SensorProjection) -> (face: Patch, lip: Patch, alignment: Alignment)? {
        func project(_ point: SIMD3<Float>) -> SIMD2<Float>? {
            sensor.project(transform * SIMD4(point, 1))
        }
        let t = transform.columns.3, normal = transform.columns.2
        let towardCamera = normalize(SIMD3(-t.x, -t.y, -t.z))
        guard frame.isTracked, frame.vertices.count == TongueMesh.faceCount,
              dot(towardCamera, SIMD3(normal.x, normal.y, normal.z)) > 0.80,
              let a = EyePose(frame, left: true)?.center, let b = EyePose(frame, left: false)?.center,
              let first = project(a), let second = project(b),
              let mouth = project((frame.vertices[24] + frame.vertices[25]) * 0.5) else { return nil }

        // Positive face X is image-right in an unmirrored frontal view.
        // Work in native sensor axes so portrait, landscape and roll all use
        // the same mapping, independent of the rotation of the preview.
        let axis = a.x > b.x ? first - second : second - first
        let span = length(axis)
        guard span >= 32 else { return nil }
        let x = axis / span
        let y = SIMD2(-x.y, x.x)
        let eyes = (first + second) * 0.5
        guard dot(mouth - eyes, y) > 0.35 * span else { return nil }

        // Measure the extent in the upright basis to avoid scale changes
        // when the phone rotates. Allow only the outer face margin offscreen.
        var low = SIMD2<Float>(repeating: .infinity)
        var high = -low
        for point in frame.vertices {
            guard let pixel = project(point) else { return nil }
            let delta = pixel - eyes
            let p = SIMD2(dot(delta, x), dot(delta, y))
            low = min(low, p)
            high = max(high, p)
        }
        let size = high - low
        guard min(size.x, size.y) > span else { return nil }
        let mid = (low + high) * 0.5
        return aligned(eyes: eyes, axis: axis, mouth: mouth, mid: mid, size: size,
                       time: frame.timestamp, generation: frame.signal("fitGeneration"), previous: previous)
    }

    private func aligned(eyes: SIMD2<Float>, axis: SIMD2<Float>, mouth: SIMD2<Float>,
                         mid: SIMD2<Float>, size: SIMD2<Float>, time: Double,
                         generation: Float?, previous: Alignment?) -> (face: Patch, lip: Patch, alignment: Alignment) {
        let span = length(axis)
        let x = axis / span, y = SIMD2(-x.y, x.x)
        var box = SIMD3(mid.x, mid.y, max(size.x, size.y)) / span
        var lipAxis = axis
        if let previous, previous.generation == generation,
           (0...0.09).contains(time - previous.time),
           distance(previous.eyeAxis, axis) < span * 0.2 {
            // The reference smooths over nine face boxes including future
            // frames. Filter only the size and center relative to the eyes
            // here, so head motion stays current without buffering images.
            box = previous.relativeBox + (box - previous.relativeBox) * 0.2
            lipAxis = (axis + previous.eyeAxis) * 0.5
        }
        let alignment = Alignment(time: time, generation: generation, eyeAxis: axis, relativeBox: box)
        let center = eyes + (x * box.x + y * box.y) * span
        let scale = Self.format.faceScale * box.z * span / Self.format.faceFrame
        // The reference mouth crop uses an inter-eye distance of 54.3 px.
        // A closed mouth is a valid articulation, so never gate on lip gap.
        return (Patch(center: center, step: x * scale), Patch(center: mouth, step: lipAxis / Self.format.lipEyeDistance), alignment)
    }

    /// Independent comparison for consented studies. Only the detector changes.
    /// Status 1 = fresh Vision observation, 2 = recent RGB alignment, 0 = missing.
    /// A failed RGB observation never falls back to mesh-guided coordinates.
    mutating func rgbPair(image: CVPixelBuffer, up: SIMD2<Float>, time: Double) -> (pixels: Data, status: UInt8) {
        let view = FaceLandmarks.View(size: SIMD2(Float(CVPixelBufferGetWidth(image)),
                                                  Float(CVPixelBufferGetHeight(image))), up: up)
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        request.constellation = .constellation76Points
        let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: view.orientation)
        let success = (try? handler.perform([request])) != nil
        let observations = request.results ?? []
        if success, observations.count == 1, let detection = observations.first,
           let points = detection.landmarks {
            func center(_ region: VNFaceLandmarkRegion2D?) -> CGPoint? {
                guard let samples = region?.normalizedPoints, !samples.isEmpty else { return nil }
                let sum = samples.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
                return CGPoint(x: sum.x / CGFloat(samples.count), y: sum.y / CGFloat(samples.count))
            }
            if let a = center(points.leftEye), let b = center(points.rightEye),
               let mouth = center(points.outerLips),
               let result = rgbSample(image, view: view, box: detection.boundingBox,
                                      a: a, b: b, lips: mouth, time: time) {
                return (result, 1)
            }
        }
        // Use only this exposure's pixels, even on a brief landmark miss.
        if observations.count < 2, let lastRGB, (0...0.09).contains(time - lastRGB.time),
           let result = sample(image, face: lastRGB.face, lip: lastRGB.lip) {
            return (result, 2)
        }
        lastRGB = nil
        rgbPrevious = nil
        return (Data(count: ReadingWire.cropBytes), 0)
    }

    mutating func rgbSample(_ image: CVPixelBuffer, view: FaceLandmarks.View, box: CGRect,
                            a: CGPoint, b: CGPoint, lips: CGPoint, time: Double) -> Data? {
        func native(_ point: CGPoint) -> SIMD2<Float> { view.native(point, in: box) }
        let eyes = (native(a) + native(b)) / 2
        let axis = a.x > b.x ? native(a) - native(b) : native(b) - native(a)
        let span = length(axis)
        guard span >= 32, span.isFinite else { return nil }
        let x = axis / span, y = SIMD2(-x.y, x.x)
        let mouth = native(lips)
        guard dot(mouth - eyes, y) > 0.35 * span else { return nil }
        let delta = native(CGPoint(x: 0.5, y: 0.5)) - eyes
        let mid = SIMD2(dot(delta, x), dot(delta, y))
        let size = SIMD2(distance(native(.zero), native(CGPoint(x: 1, y: 0))),
                         distance(native(.zero), native(CGPoint(x: 0, y: 1))))
        guard min(size.x, size.y) > span, max(size.x, size.y) < 6 * span else { return nil }
        let crops = aligned(eyes: eyes, axis: axis, mouth: mouth, mid: mid, size: size,
                            time: time, generation: nil, previous: rgbPrevious)
        guard let result = sample(image, face: crops.face, lip: crops.lip) else { return nil }
        lastRGB = (time, crops.face, crops.lip)
        rgbPrevious = crops.alignment
        return result
    }

    private struct Patch {
        let center, step: SIMD2<Float>

        func fits(width: Int, height: Int) -> Bool {
            let r = Float(side - 1) * 0.5 * (abs(step.x) + abs(step.y))
            return center.x >= r && center.y >= r &&
                center.x + r <= Float(width - 1) && center.y + r <= Float(height - 1)
        }

        func sample(_ plane: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int,
                    into out: UnsafeMutableBufferPointer<UInt8>, face: Bool) {
            // Mirror the reference face sampler's half-resolution pass without
            // making a second sensor-sized image. Keep lips at native detail.
            let reduce = face && length_squared(step) >= 4 && width >= 4 && height >= 4
            let scale = reduce ? 2 : 1
            let columns = width / scale, rows = height / scale
            let start = face ? 0 : side * side
            // dual_crops.swift uses offsets -44..<44. MouthCropper samples
            // around the midpoint between pixels 43 and 44.
            let half = Float(face ? side : side - 1) * 0.5
            let end = SIMD2(Float(columns - 1), Float(rows - 1))
            let origin = (center + 0.5) / Float(scale) - 0.5
            let dx = step / Float(scale)
            let dy = SIMD2(-dx.y, dx.x)
            func value(_ p: UnsafePointer<UInt8>) -> Float {
                guard reduce else { return Float(p[0]) }
                return Float(Int(p[0]) + Int(p[1]) + Int(p[stride]) + Int(p[stride+1])) * 0.25
            }
            for row in 0..<side {
                let base = origin + dy * (Float(row) - half)
                for col in 0..<side {
                    let p = clamp(base + dx * (Float(col) - half), min: .zero, max: end)
                    let i = min(Int(p.x), columns - 2), j = min(Int(p.y), rows - 2)
                    let u = p.x - Float(i), v = p.y - Float(j)
                    let src = plane + (j * stride + i) * scale
                    let next = src + stride * scale
                    let top = value(src) * (1 - u) + value(src + scale) * u
                    let bottom = value(next) * (1 - u) + value(next + scale) * u
                    out[start + row * side + col] = UInt8((top * (1 - v) + bottom * v).rounded())
                }
            }
        }
    }
}
#endif
