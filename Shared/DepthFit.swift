#if os(iOS) || SWIFT_PACKAGE
import AVFoundation
import simd

struct DepthFit {
    typealias Result = (offsets: [Float], weights: [Float])
    private(set) var holdFraction: Float = 1
    /// Predicted range minus measured range for the current accepted absolute
    /// depth map. This is separate from the raw sample returned by measuredPoint.
    private(set) var acceptedBias: Float?
    private var metricSource: (id: ObjectIdentifier, projection: SensorProjection)?
    private var baseline = [Float]()
    private var provisional: (time: Double, scale: Float?, values: [Float])?
    private var previousFrame: Observation?
    private var acceptedPoints = [SIMD3<Float>]()
    private var consensus = BiasConsensus()
    private var lastSeen = -Double.infinity
    private var lastAccepted = -Double.infinity
    private static let hold: Double = 0.14
    private static let expiry: Double = 0.20
    private var depthPose: simd_float4x4?
    private var relativeScale: Float?
    private var cached: Result = ([], [])

    mutating func reset() { self = Self() }

    mutating func residuals(_ vertices: [SIMD3<Float>], indices: [UInt16], visibility: [Float], time: Double,
                            depth: AVDepthData?, depthTime: Double, transform: simd_float4x4,
                            optical: [SIMD2<Float>] = [], opticalSupport: [Float] = [],
                            projection: SensorProjection, shapes: inout [String: Float]) -> Result {
        fit(vertices, indices: indices, visibility: visibility, time: time, map: depth?.depthDataMap,
            depthTime: depthTime, transform: transform, relative: depth?.depthDataAccuracy == .relative,
            quality: (depth?.depthDataQuality == .low ? 0.55 : 1) * (depth?.isDepthDataFiltered == true ? 0.8 : 1),
            optical: optical, opticalSupport: opticalSupport, projection: projection, shapes: &shapes)
    }

    /// Synchronously consumes the map. Return residual displacement along
    /// face-local Z in meters, with confidence separate for the surface solve.
    mutating func fit(_ vertices: [SIMD3<Float>], indices: [UInt16] = [], visibility: [Float], time: Double,
                      map: CVPixelBuffer?, depthTime: Double, transform: simd_float4x4,
                      relative: Bool = false, quality: Float = 1, optical: [SIMD2<Float>] = [],
                      opticalSupport: [Float] = [], projection: SensorProjection, shapes: inout [String: Float]) -> Result {
        let count = vertices.count
        holdFraction = 1
        acceptedBias = nil
        metricSource = nil
        let zero = [Float](repeating: 0, count: count)
        let empty: Result = (zero, zero)
        guard time.isFinite, count > 0, count == visibility.count,
              transform.columns.2.z > 0.55, (0.18...0.95).contains(-transform.columns.3.z) else {
            reset()
            return empty
        }
        if time <= (previousFrame?.time ?? -.infinity) || baseline.count != count {
            reset()
            baseline = [Float](repeating: .nan, count: count)
            cached = empty
        }

        // The optical fit estimates where this vertex's patch moved on its
        // face-local XY plane. Sample depth at that ray, including its change
        // of camera-axis depth in a non-frontal pose.
        var points = vertices
        if optical.count == count, opticalSupport.count == count {
            for i in vertices.indices where visibility[i] > 0.15 && opticalSupport[i] > 0 {
                let length = simd_length(optical[i])
                guard length.isFinite, length > 0, opticalSupport[i].isFinite else { continue }
                let delta = optical[i] * (min(1, opticalSupport[i]) / max(1, length / 0.003))
                points[i] += SIMD3(delta.x, delta.y, 0)
            }
        }
        let frame = Observation(time: time, transform: transform, points: points, visibility: visibility)
        let priorFrame = previousFrame
        previousFrame = frame
        if map != nil { shapes["depthAvailable"] = 1 }
        if relative { shapes["depthRelative"] = 1 }
        let age = time - lastAccepted
        if let old = depthPose, age < Self.expiry,
           distance(old.columns.3, transform.columns.3) > 0.035 ||
           dot(old.columns.2, transform.columns.2) < 0.97 || dot(old.columns.0, transform.columns.0) < 0.97 {
            // No carry across a large pose jump.
            depthPose = nil
            cached = empty
            return empty
        }
        // A blink, lip closure or local occlusion can invalidate just one
        // correspondence. Do not revive it later from the same held map.
        if age < Self.expiry, acceptedPoints.count == count {
            for i in vertices.indices where cached.weights[i] > 0 {
                if visibility[i] <= 0.15 || !(distance_squared(points[i], acceptedPoints[i]) < 0.003 * 0.003) {
                    cached.offsets[i] = 0
                    cached.weights[i] = 0
                }
            }
        }

        // A missing or rejected map never replaces the last accepted field,
        // advances its lifetime, or writes to the per-anchor bias estimate.
        func recent() -> Result {
            let fade = Float(min(1, (Self.expiry - age) / (Self.expiry - Self.hold)))
            guard fade > 0 else { return empty }
            var held = empty
            var supported = 0
            for i in vertices.indices where visibility[i] > 0.15 && cached.weights[i] > 0 {
                held.offsets[i] = cached.offsets[i] * fade
                held.weights[i] = min(visibility[i], cached.weights[i])
                supported += 1
            }
            if supported > 0 {
                holdFraction = fade
                shapes["depthHeld"] = 1
                shapes["depthAge"] = Float(max(0,age))
                shapes["depthSupport"] = Float(supported) / Float(count)
                if relativeScale != nil { shapes["depthHeldRelative"] = 1 }
            }
            return held
        }

        guard let map, depthTime > 0, depthTime > lastSeen, abs(time - depthTime) <= 0.025 else {
            return recent()
        }
        lastSeen = depthTime
        shapes["depthFresh"] = 1
        shapes["depthSkew"] = Float(abs(time - depthTime))
        let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
        let required = max(12, count / 12)
        guard let sensor = projection.resized(width: width, height: height),
              let aligned = frame.aligned(to: depthTime, previous: priorFrame),
              let samples = Plane.read(map, vertices: aligned.points, visibility: aligned.visibility,
                                       transform: aligned.transform, projection: sensor) else { return recent() }
        shapes["depthCandidates"] = Float(samples.count) / Float(count)
        guard samples.count >= required, quality > 0, quality.isFinite else { return recent() }

        // A single map in another accuracy mode or scale must not wipe the
        // reference. Reacquire a persistent change once the old field expires.
        var scale: Float = 1
        if relative {
            scale = samples.map { $0.predicted / $0.observed }.sorted()[samples.count / 2]
            guard abs(scale - 1) < 0.15 else { return recent() }
        }
        let changed = relative != (relativeScale != nil) || abs(scale - (relativeScale ?? scale)) > 0.025
        if changed && age < Self.expiry { return recent() }
        var nextBaseline = changed ? [Float](repeating: .nan, count: count) : baseline
        var nextProvisional = [Float](repeating: .nan, count: count)
        let confirming = provisional.flatMap { prior -> [Float]? in
            guard depthTime - prior.time < Self.expiry, (prior.scale != nil) == relative,
                  abs(scale - (prior.scale ?? scale)) <= 0.025 else { return nil }
            return prior.values
        }

        // Estimate camera-axis translation BEFORE clipping individual changes.
        // Subtracting it after projection would create a tilt-dependent warp.
        // Established vertices compare against their own reference geometry.
        var errors = [Float]()
        errors.reserveCapacity(samples.count)
        for sample in samples {
            let bias = nextBaseline[sample.index]
            let reference = bias.isFinite ? bias / sample.facing : 0
            errors.append(sample.predicted - sample.observed * scale - reference)
        }
        let sorted = errors.sorted()
        let common = sorted[sorted.count / 2]
        let spread = sorted[3 * sorted.count / 4] - sorted[sorted.count / 4]
        shapes["depthBias"] = min(1, abs(common))
        shapes["depthSpread"] = min(1, spread)
        if abs(common) > 0.045 {
            // Gross disagreement, e.g. a hand over the camera. Stop immediately.
            cached = empty
            consensus = BiasConsensus()
            provisional = nil
            return empty
        }

        var reliability = quality
        var needsConfirmation = false
        if abs(common) >= 0.018 {
            let range = -aligned.transform.columns.3.z
            // Keep the range-dependent gate for an individual map. Even
            // at long range, offsets over 30 mm require repeat observations.
            let limit = min(0.03, max(0.018, range * 0.09 - 0.021))
            needsConfirmation = abs(common) >= limit || spread >= 0.009
            let matches = consensus.observe(common, errors: errors, samples: samples, points: aligned.points,
                                            time: depthTime, required: required, range: range)
            guard matches >= (needsConfirmation ? 3 : 1),
                  !needsConfirmation || range >= 0.50 else { return recent() }
            reliability *= 0.65
        } else {
            consensus = BiasConsensus()
        }

        let dt = Float(min(1.0 / 15, depthTime - lastAccepted))
        let response = 1 - exp(-23 * dt)
        let quietResponse = 1 - exp(-15 * dt)
        let weightResponse = 1 - exp(-6 * dt)
        let previous = age < Self.expiry ? cached : empty
        var supported = 0
        var result = empty
        for (k, sample) in samples.enumerated() {
            let i = sample.index
            let difference = sample.predicted - sample.observed * scale - common
            guard abs(difference) < 0.016 else { continue }
            // Project only the residual along this ray onto local face Z.
            let z = difference * sample.facing
            if !nextBaseline[i].isFinite {
                if needsConfirmation && abs(errors[k] - common) >= 0.0045 { continue }
                // Large first-frame residuals may be a single bad patch.
                // Require agreement before treating them as lasting identity.
                if abs(z) > 0.002 && !(abs(z - (confirming?[i] ?? .nan)) < 0.0015) {
                    nextProvisional[i] = z
                    continue
                }
                nextBaseline[i] = z
            }
            let motion = z - nextBaseline[i]
            guard abs(motion) < 0.007 else { continue }
            // A sample cannot be both a visible movement and a new rest
            // position. Recenter only inside the noise floor.
            let floor: Float = 0.00025
            if abs(motion) < floor { nextBaseline[i] += motion * min(0.15, dt * 2) }
            let gain = min(1, max(0, (abs(motion) - floor) / 0.0008))
            result.offsets[i] = max(-0.005, min(0.005, motion)) * gain
            result.weights[i] = min(1, visibility[i] * reliability * sample.confidence * (relative ? 0.55 : 1))
            supported += 1
        }
        provisional = (depthTime, relative ? scale : nil, nextProvisional)
        guard supported >= required else { return recent() }
        if !indices.isEmpty { Self.rejectSpikes(&result, vertices: vertices, indices: indices) }
        for i in vertices.indices where result.weights[i] > 0 {
            let target = result.offsets[i]
            let old = previous.offsets[i]
            let alpha = max(abs(old), abs(target)) < 0.001 ? quietResponse : response
            result.offsets[i] = old + alpha * (target - old)
            let confidence = result.weights[i]
            let prior = previous.weights[i]
            let smoothed = prior > 0 ? prior + weightResponse * (confidence - prior) : confidence
            result.weights[i] = min(visibility[i], smoothed)
        }
        shapes["depthSupport"] = Float(supported) / Float(count)
        shapes["depthAge"] = Float(max(0, time - depthTime))
        baseline = nextBaseline
        relativeScale = relative ? scale : nil
        acceptedBias = relative ? nil : common
        if !relative, quality == 1, abs(time - depthTime) <= 0.005 {
            metricSource = (ObjectIdentifier(map), projection)
        }
        depthPose = aligned.transform
        acceptedPoints = aligned.points
        lastAccepted = depthTime
        cached = result
        return result
    }

    /// A visible tip needs its own current metric measurement. Filtered
    /// AVDepthData may contain temporal hole filling, so cannot establish it.
    func measuredPoint(at pixel: SIMD2<Float>, near lip: SIMD3<Float>, time: Double,
                       depth: AVDepthData?, depthTime: Double, projection: SensorProjection) -> SIMD3<Float>? {
        guard let depth, depth.depthDataQuality == .high, depth.depthDataAccuracy == .absolute,
              !depth.isDepthDataFiltered else { return nil }
        return measuredPoint(at: pixel, near: lip, time: time, map: depth.depthDataMap,
                             depthTime: depthTime, projection: projection)
    }

    func measuredPoint(at pixel: SIMD2<Float>, near lip: SIMD3<Float>, time: Double,
                       map: CVPixelBuffer, depthTime: Double, projection: SensorProjection) -> SIMD3<Float>? {
        guard let source = metricSource, source.id == ObjectIdentifier(map), source.projection == projection,
              let frame = previousFrame, frame.time == time, lastAccepted == depthTime, let bias = acceptedBias,
              (0.12...1).contains(-lip.z), let ray = projection.ray(at: pixel),
              let sensor = projection.resized(width: CVPixelBufferGetWidth(map), height: CVPixelBufferGetHeight(map)),
              let sample = sensor.project(SIMD4(ray, 1)),
              let z = Plane.withLocked(map, { $0.patch(sample, near: -lip.z, direct: true)?.z }) else { return nil }
        // Use the face registration only to reject chin/background/foreground
        // samples. Return the measured Z, never the prior or the bias-adjusted Z.
        let delta = ray * (z + bias) - lip
        let normal = frame.transform.columns.2
        guard length(delta) <= 0.075, dot(delta, SIMD3(normal.x, normal.y, normal.z)) > 0.002 else { return nil }
        return ray * z
    }

    private struct Observation {
        let time: Double
        var transform: simd_float4x4
        var points: [SIMD3<Float>]
        var visibility: [Float]

        /// ARFrame's color and depth exposure times can differ. Interpolate
        /// pose and expression only between measured samples, never predict
        /// a future expression. Without a bracket, reject moving patches.
        func aligned(to depthTime: Double, previous: Self?) -> Self? {
            let skew = time - depthTime
            guard abs(skew) > 0.0005 else { return self }
            guard let previous, time - previous.time <= 0.05 else {
                return abs(skew) <= 0.005 ? self : nil
            }
            let fraction = Float(skew / (time - previous.time))
            let bracketed = (0...1).contains(fraction)
            var aligned = self
            if bracketed {
                let orientation = simd_slerp(simd_quatf(transform), simd_quatf(previous.transform), fraction)
                aligned.transform = simd_float4x4(orientation)
                let origin = transform.columns.3
                aligned.transform.columns.3 = origin + (previous.transform.columns.3 - origin) * fraction
            }
            for i in points.indices where visibility[i] > 0.15 {
                let delta = previous.points[i] - points[i]
                if previous.visibility[i] <= 0.15 || !(length(delta) * abs(fraction) < 0.003) {
                    aligned.visibility[i] = 0
                } else if bracketed {
                    aligned.points[i] += delta * fraction
                } else {
                    let old = previous.transform * SIMD4(previous.points[i], 1)
                    let now = transform * SIMD4(points[i], 1)
                    if !(distance(old, now) * abs(fraction) < 0.001) { aligned.visibility[i] = 0 }
                }
            }
            return aligned
        }
    }

    /// With large range discrepancies the raw IQR can include unrelated,
    /// locally planar patches. Require a persistent, spatially distributed
    /// majority within a 9 mm band before trusting only that common bias.
    private struct BiasConsensus {
        private var time = -Double.infinity
        private var bias: Float = 0
        private var streak = 0

        mutating func observe(_ common: Float, errors: [Float], samples: [Sample], points: [SIMD3<Float>],
                              time: Double, required: Int, range: Float) -> Int {
            guard abs(common) < min(0.04, 0.07 * range) else {
                self = Self()
                return 0
            }
            var low = Float.infinity, high = -Float.infinity
            var inliers = 0, left = 0, right = 0
            for k in samples.indices where abs(errors[k] - common) < 0.0045 {
                let point = points[samples[k].index]
                if point.x < -0.01 { left += 1 }
                if point.x > 0.01 { right += 1 }
                low = min(low, point.y)
                high = max(high, point.y)
                inliers += 1
            }
            guard inliers >= required, inliers * 2 > samples.count,
                  min(left, right) * 10 >= inliers, high - low >= 0.02 else {
                self = Self()
                return 0
            }
            if time - self.time > 0.2 || abs(common - bias) >= 0.0045 {
                streak = 0
                bias = common
            }
            self.time = time
            streak += 1
            bias += 0.25 * (common - bias)
            return streak
        }
    }

    /// A smooth but misplaced 3x3 patch can still move an isolated vertex.
    /// Allow only motion corroborated along short mesh edges. Capping each
    /// neighbor's vote prevents one spike from endorsing a whole region.
    private static func rejectSpikes(_ field: inout Result, vertices: [SIMD3<Float>], indices: [UInt16]) {
        var votes = [SIMD2<Float>](repeating: .zero, count: vertices.count)
        func vote(_ i: Int, _ j: Int) {
            let target = field.offsets[i]
            guard target != 0, field.weights[j] > 0,
                  distance_squared(vertices[i], vertices[j]) < 0.015 * 0.015 else { return }
            let limit = max(0.0006, 0.75 * abs(target))
            let agreement = max(-1, min(1, field.offsets[j] / limit))
            votes[i] += SIMD2(agreement, 1) * field.weights[j]
        }
        for k in stride(from: 0, to: indices.count - 2, by: 3) {
            let a = Int(indices[k]), b = Int(indices[k + 1]), c = Int(indices[k + 2])
            guard max(a, b, c) < vertices.count else { continue }
            vote(a, b); vote(a, c)
            vote(b, a); vote(b, c)
            vote(c, a); vote(c, b)
        }
        for i in vertices.indices where field.offsets[i] != 0 {
            let aligned = field.offsets[i] > 0 ? votes[i].x : -votes[i].x
            let gain = min(1, max(0, 1.6 * aligned / max(1, votes[i].y)))
            field.offsets[i] *= gain
        }
    }

    private struct Sample {
        let index: Int
        let predicted, observed, facing, confidence: Float
    }

    private struct Plane {
        let base: UnsafeRawPointer
        let width, height, stride, bytes: Int
        let disparity: Bool

        static func withLocked<T>(_ map: CVPixelBuffer, _ read: (Self) -> T?) -> T? {
            let bytes: Int, disparity: Bool
            switch CVPixelBufferGetPixelFormatType(map) {
            case kCVPixelFormatType_DepthFloat32: (bytes, disparity) = (4, false)
            case kCVPixelFormatType_DepthFloat16: (bytes, disparity) = (2, false)
            case kCVPixelFormatType_DisparityFloat32: (bytes, disparity) = (4, true)
            case kCVPixelFormatType_DisparityFloat16: (bytes, disparity) = (2, true)
            default: return nil
            }
            guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
            let plane = Plane(base: base, width: CVPixelBufferGetWidth(map), height: CVPixelBufferGetHeight(map),
                              stride: CVPixelBufferGetBytesPerRow(map), bytes: bytes, disparity: disparity)
            guard plane.stride >= bytes * plane.width else { return nil }
            return read(plane)
        }

        static func read(_ map: CVPixelBuffer, vertices: [SIMD3<Float>], visibility: [Float],
                         transform: simd_float4x4, projection: SensorProjection) -> [Sample]? {
            withLocked(map) { plane in
                var samples = [Sample]()
                samples.reserveCapacity(vertices.count)
                let axis = transform.columns.2
                for i in vertices.indices where visibility[i] > 0.15 {
                    let p = transform * SIMD4(vertices[i], 1)
                    guard (0.12...1).contains(-p.z) else { continue }
                    let facing = dot(p, axis) / p.z
                    guard (0.5...1.25).contains(facing), let pixel = projection.project(p),
                          let hit = plane.patch(pixel, near: -p.z) else { continue }
                    samples.append(Sample(index: i, predicted: -p.z, observed: hit.z, facing: facing, confidence: hit.confidence))
                }
                return samples
            }
        }

        // Trim both extremes. Reject holes, silhouettes and mixed foreground
        // neighborhoods rather than allowing a single bright spot to pull a lip.
        func patch(_ p: SIMD2<Float>, near expected: Float, direct: Bool = false) -> (z: Float, confidence: Float)? {
            guard p.x >= 0.5, p.x < Float(width) - 1.5, p.y >= 0.5, p.y < Float(height) - 1.5 else { return nil }
            let col = Int(p.x + 0.5), row = Int(p.y + 0.5)
            let center = row * stride + col * bytes
            var count: Float = 0, sum: Float = 0, low: Float = 2, high: Float = 0
            var gradient = SIMD2<Float>.zero, squares: Float = 0
            var central = Float.nan
            for y in -1...1 {
                for x in -1...1 {
                    let offset = center + y * stride + x * bytes
                    let raw = bytes == 4 ? base.loadUnaligned(fromByteOffset: offset, as: Float.self)
                                         : Float(base.loadUnaligned(fromByteOffset: offset, as: Float16.self))
                    let z = disparity ? 1 / raw : raw
                    guard (0.1...1.2).contains(z) else {
                        if x == 0 && y == 0 { return nil }
                        continue
                    }
                    if x == 0 && y == 0 { central = z }
                    let d = z - expected
                    if count == 0 { low = d; high = d }
                    low = min(low, d)
                    high = max(high, d)
                    count += 1
                    sum += d
                    squares += d * d
                    gradient += d * SIMD2(Float(x), Float(y))
                }
            }
            // A 3×3 patch covers more skin farther from the phone. Allow
            // steeper slopes only on complete, locally planar patches.
            let span = high - low
            let scale = count == 9 ? min(1.55, max(1, expected / 0.45)) : 1
            guard count >= 6, span < 0.009 * scale else { return nil }
            if direct && (count != 9 || span >= 0.005) { return nil }
            var confidence = (count / 9) * max(0.15, 1 - span * 70)
            var z = expected + (sum - low - high) / (count - 2)
            if count == 9 {
                // Fit the local plane only across a coherent, complete patch.
                // Six is the sum of squared x (or y) offsets in a 3x3 grid.
                let error = squares - sum * sum / 9 - length_squared(gradient) / 6
                if direct {
                    // Neighbors validate the center. They never fill a hole,
                    // smooth a mixed edge, or substitute a fitted position.
                    guard error < 0.000002, abs(central - expected - sum / 9) < 0.001 else { return nil }
                    return (central, confidence)
                }
                guard error < 0.000009 * scale * scale else { return nil }
                if error > 0.000009 { confidence *= 0.45 }
                if error < 0.000002 {
                    z += dot(gradient, p - SIMD2(Float(col), Float(row))) / 6
                }
            }
            return (z, confidence)
        }
    }
}
#endif
