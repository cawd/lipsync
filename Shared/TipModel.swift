#if os(iOS) || SWIFT_PACKAGE
import CoreImage
import CoreML
import Synchronization
import simd

/// Optional front-view OroSense lateralization model. The model sees a square
/// aligned to the tracked face, before display rotation or selfie mirroring.
/// A location is in the face plane in meters from the lip midpoint, +Y up.
enum TipModel {
    static let size = 1280
    static let span: Float = 0.16

    struct Crop: Sendable {
        let center, right: SIMD2<Float> // native pixels, right is pixels/meter

        init?(center: SIMD2<Float>, right: SIMD2<Float>) {
            guard all(abs(center) .< 16000), (500...20000).contains(length(right)) else { return nil }
            self.center = center
            self.right = right
        }

        /// Inverse crop, from the upright model plane back to sensor pixels.
        func pixel(at offset: SIMD2<Float>) -> SIMD2<Float> {
            center + right * offset.x + SIMD2(right.y,-right.x) * offset.y
        }

        // Core Image has a bottom-left origin at a pixel corner. The model
        // returns coordinates from the top-left corner of its 1280 square.
        func transform(height: Int) -> CGAffineTransform {
            let scale = Float(size) / (span * length_squared(right))
            let x = CGFloat(right.x * scale), y = CGFloat(right.y * scale)
            let cx = CGFloat(center.x) + 0.5, cy = CGFloat(height) - CGFloat(center.y) - 0.5
            return CGAffineTransform(a: x, b: y, c: -y, d: x,
                                     tx: 640 - x * cx + y * cy, ty: 640 - y * cx - x * cy)
        }
    }

    struct Detection: Sendable {
        let offset: SIMD2<Float>
        let confidence: Float
    }

    /// Intersect an image ray with the same face-local plane as the RGB
    /// samples. This is a 2D estimate, never a measurement of the tip depth.
    struct Plane: Sendable {
        let projection: SensorProjection
        let transform: simd_float4x4
        let origin: SIMD3<Float>

        func offset(at pixel: SIMD2<Float>) -> SIMD2<Float>? {
            guard let ray = projection.ray(at: pixel) else { return nil }
            let inverse = simd_inverse(transform)
            let eye = inverse.columns.3, direction = inverse * SIMD4(ray,0)
            guard direction.z < -0.5 else { return nil }
            let scale = (origin.z - eye.z) / direction.z
            guard (0.09...1.0).contains(scale) else { return nil }
            let point = eye + direction * scale
            let delta = SIMD2(point.x - origin.x, point.y - origin.y)
            guard abs(delta.x) <= 0.05, abs(delta.y) <= 0.08 else { return nil }
            return delta
        }
    }

    /// Pinned export: [batch, cx cy w h score + 4 × (x y visibility), proposals].
    /// The proposals are in input pixels. Verify both corners and the upper
    /// lip against this face. Only one face is tracked so keep the best match.
    static func decode(_ result: MLMultiArray, gap: Float) -> Detection? {
        guard result.dataType == .float32, result.shape == [1,17,33600] else { return nil }
        return result.withUnsafeBytes { raw in
            let s = result.strides.map(\.intValue)
            let p = raw.bindMemory(to: Float.self)
            guard s.count == 3, s[1] > 0, s[2] > 0, 16*s[1] + 33599*s[2] < p.count else { return nil }
            var best: Detection?
            for i in 0..<33600 {
                let base = i*s[2]
                func value(_ channel: Int) -> Float { p[base + channel*s[1]] }
                let score = value(4)
                guard (0.52...1).contains(score), (0.70...1).contains(value(13)),
                      value(7) > 0.45, value(10) > 0.45, value(16) > 0.45 else { continue }
                let confidence = score * value(13)
                guard confidence > (best?.confidence ?? 0) else { continue }
                func point(_ k: Int) -> SIMD2<Float> {
                    SIMD2(value(k) - 640, 640 - value(k+1)) * (span / Float(size))
                }
                let a = point(5), b = point(8), tip = point(11), upper = point(14)
                guard (0.022...0.092).contains(abs(b.x - a.x)), abs(a.x + b.x) < 0.027,
                      abs(a.y) < 0.024, abs(b.y) < 0.024, abs(upper.x) < 0.013,
                      (-0.005...0.019).contains(upper.y - gap * 0.5),
                      abs(tip.x) < 0.045, (-0.055...0.008).contains(tip.y + gap * 0.5) else { continue }
                best = Detection(offset: tip, confidence: confidence)
            }
            return best
        }
    }

    // Only the queue accesses the Core Image context and MLModel.
    private final class Worker: @unchecked Sendable {
        let queue = DispatchQueue(label: "LipSync.tip", qos: .userInitiated)
        let busy = Mutex(false)
        lazy var context = CIContext(options: [.cacheIntermediates: false])
        lazy var model: MLModel? = {
            guard let url = Bundle.main.url(forResource: "OroSenseFront", withExtension: "mlmodelc") else { return nil }
            let config = MLModelConfiguration()
            config.computeUnits = .all
            return try? MLModel(contentsOf: url, configuration: config)
        }()
        func predict(_ source: CVPixelBuffer, crop: Crop, gap: Float) throws -> Detection? {
            guard let model else { throw CocoaError(.fileReadCorruptFile) }
            var buffer: CVPixelBuffer?
            let options = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
            CVPixelBufferCreate(nil, size, size, kCVPixelFormatType_32BGRA, options, &buffer)
            guard let buffer else { return nil }
            let scaled = CIImage(cvPixelBuffer: source).transformed(by: crop.transform(height: CVPixelBufferGetHeight(source)))
            context.render(scaled, to: buffer, bounds: CGRect(x: 0, y: 0, width: size, height: size),
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            let inputs = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: buffer)])
            let result = try model.prediction(from: inputs)
            guard let array = result.featureValue(for: "var_1344")?.multiArrayValue else { return nil }
            return decode(array, gap: gap)
        }
    }
    private static let worker = Worker()
    private struct Input: @unchecked Sendable { let image: CVPixelBuffer }

    final class Stream: Sendable {
        private struct Result: Sendable {
            let time: Double
            let gap: Float
            let detection: Detection?
        }
        private let last = Mutex<Result?>(nil)
        private let submitted = Mutex(-Double.infinity)
        private let installed = Bundle.main.url(forResource: "OroSenseFront", withExtension: "mlmodelc") != nil

        func sample(image: CVPixelBuffer, time: Double, crop: Crop, plane: Plane, gap: Float,
                    since: Double, shapes: inout [String: Float]) -> Detection? {
            guard installed else { return nil }
            let result = last.withLock { $0 }
            if submitted.withLock({ time - $0 >= 1.0 / 15 - 0.001 }),
               ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
               worker.busy.withLock({ busy in if busy { return false }; busy = true; return true }) {
                submitted.withLock { $0 = time }
                let input = Input(image: image)
                worker.queue.async { [self] in
                    defer { worker.busy.withLock { $0 = false } }
                    autoreleasepool {
                        do {
                            // Correct the offset using the original pose and
                            // lens even if the phone turns during inference.
                            let candidate = try worker.predict(input.image, crop: crop, gap: gap)
                            let detection = candidate.flatMap { proposal in
                                plane.offset(at: crop.pixel(at: proposal.offset)).map {
                                    Detection(offset: $0, confidence: proposal.confidence)
                                }
                            }
                            last.withLock { $0 = Result(time: time, gap: gap, detection: detection) }
                        } catch { last.withLock { $0 = nil } }
                    }
                }
            }
            guard let result, result.time > since, (0...0.095).contains(time - result.time),
                  abs(result.gap - gap) < 0.005 else { return nil }
            shapes["tipInference"] = 1
            shapes["tipInferenceAge"] = Float(time - result.time)
            shapes["tipModelScore"] = result.detection?.confidence
            return result.detection
        }
    }
}
#endif
