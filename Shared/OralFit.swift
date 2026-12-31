#if os(iOS) || SWIFT_PACKAGE
import simd

/// Fit visible tongue tissue in the same lip-local coordinates on either side
/// of the opening. Keep only geometry between frames, never sampled colors.
struct OralFit {
    /// Native image coordinates of a current, untruncated visible tip.
    private(set) var tipPixel: SIMD2<Float>?

    private static let columns = 37, rows = 19
    private struct Patch {
        var bounds: SIMD4<Float> // center X, center Y, width, height
        var profile: [SIMD2<Float>] // lower and upper visible edges, in lip gaps
        var toothEdge: Bool
        var upperTeeth, lowerTeeth: UInt8
    }
    private enum Evidence {
        case hidden, weak, patch(Patch)
    }

    private var lastFrame = -Double.infinity
    private var lastHit = -Double.infinity
    private var lastOutsideHit = -Double.infinity
    private var patch: Patch?
    private var visible = false
    private var outside: SIMD3<Float>?
    private var middle: SIMD2<Float>?

    mutating func refine(_ vertices: [SIMD3<Float>], time: Double, camera: FaceCamera,
                         shapes: inout [String: Float]) {
        tipPixel = nil
        for key in ["internalTongueVisible", "internalTongueAge", "internalTongueToothEdge", "internalTongueX", "internalTongueY",
                    "internalTongueUpperTeeth", "internalTongueLowerTeeth",
                    "internalTongueWidth", "internalTongueHeight", "opticalTongueVisible",
                    "opticalTongueX", "opticalTongueWidth", "opticalTongueDrop",
                    "tongueMidX", "tongueMidWidth"] {
            shapes[key] = nil
        }
        for i in 0..<TongueMesh.profileCount {
            shapes[TongueMesh.topKey(i)] = nil
            shapes[TongueMesh.bottomKey(i)] = nil
        }
        guard time.isFinite, time > lastFrame, vertices.count == TongueMesh.faceCount, camera.frontal,
              (shapes["mouthOccluded"] ?? 0) == 0, (shapes["mouthClose"] ?? 0) < 0.65 else {
            self = Self()
            return
        }
        let a = vertices[24], b = vertices[25]
        let lower = a.y < b.y ? a : b, upper = a.y < b.y ? b : a
        let gap = upper.y - lower.y
        let amount = shapes["tongueOut"] ?? 0
        guard (0.003...0.050).contains(gap), (0...1).contains(amount) else {
            self = Self()
            return
        }
        let dt = Float(time - lastFrame)
        lastFrame = time
        if dt > 0.060 { outside = nil; middle = nil }
        let extending = amount > (outside == nil ? TongueMesh.extensionThreshold : 0.08)
        var anchor: SIMD4<Float>?
        // The grace interval is measured from the last strong detection.
        // A string of weak frames cannot keep the patch alive indefinitely.
        if time - lastHit > 0.060 { patch = nil; visible = false }
        switch Self.interior(lower, upper, camera: camera, shapes: shapes, prior: visible ? patch : nil) {
        case .weak where visible && !extending:
            patch?.toothEdge = false
            patch?.upperTeeth = 0
            patch?.lowerTeeth = 0
        case .hidden, .weak:
            patch = nil
            visible = false
        case .patch(var next):
            anchor = next.bounds
            // Reconfirm a distant replacement instead of sweeping through the
            // unobserved space between two disconnected regions.
            if let previous = patch,
               abs(previous.bounds.x - next.bounds.x) < max(0.20, next.bounds.z * 0.8) {
                let alpha = 1 - exp(-Float(time - lastHit) / 0.025)
                let observed = next.bounds
                next.bounds = previous.bounds + (observed - previous.bounds) * alpha
                // Shrinking silhouettes may reflect occlusion by teeth or
                // lips. Never keep the old side edge over hidden tissue.
                if observed.z < previous.bounds.z * 0.90 {
                    next.bounds.x = observed.x
                    next.bounds.z = observed.z
                }
                if observed.w < previous.bounds.w * 0.90 {
                    next.bounds.y = observed.y
                    next.bounds.w = observed.w
                }
                for i in next.profile.indices {
                    let now = next.profile[i], old = previous.profile[i]
                    // Let a moving occluder cut into the silhouette immediately.
                    let edge = old + (now - old) * alpha
                    let clipped = SIMD2(max(now.x, edge.x), min(now.y, edge.y))
                    if clipped.y - clipped.x >= (now.y - now.x) * 0.65 { next.profile[i] = clipped }
                }
                visible = true
            } else {
                visible = false
            }
            patch = next
            lastHit = time
        }
        if extending {
            let center = (lower + upper) * 0.5
            let depth = max(a.z, b.z) + 0.012 * amount
            var target = Self.protrusion(center, lip: lower.y, depth: depth, camera: camera, anchor: anchor)
            if let target {
                lastOutsideHit = time
                tipPixel = target.tip
                if let sample = target.middle {
                    let old = middle ?? sample
                    let alpha: Float = distance(old,sample) > 8 ? 1 : 1 - exp(-dt / 0.014)
                    let mid = old + (sample - old) * alpha
                    middle = mid
                    // Offset and half-width halfway down the exposed blade.
                    shapes["tongueMidX"] = 0.5 + mid.x / 100
                    shapes["tongueMidWidth"] = mid.y / 30
                }
            } else if let outside, time - lastOutsideHit <= 0.045, amount > TongueMesh.extensionThreshold,
                      let faint = Self.protrusion(center, lip: lower.y, depth: depth, camera: camera,
                                                 anchor: anchor, minimumRed: 5),
                      abs(outside.x - faint.shape.x) < 0.15, abs(outside.z - faint.shape.z) < 0.15 {
                // Briefly accept weaker color only with a fresh, connected
                // run near the previous tip. Occlusion still clears at once.
                target = faint
            }
            if let target {
                let alpha = 1 - exp(-dt / 0.025)
                let old = outside ?? target.shape
                outside = old + (target.shape - old) * alpha
                shapes["opticalTongueVisible"] = 1
            } else {
                outside = nil
            }
            if let outside {
                shapes["opticalTongueX"] = outside.x
                shapes["opticalTongueWidth"] = outside.y
                shapes["opticalTongueDrop"] = outside.z
            }
        } else {
            outside = nil
        }
        if shapes["tongueMidX"] == nil { middle = nil }
        guard visible, let patch else { return }
        shapes["internalTongueX"] = patch.bounds.x
        shapes["internalTongueY"] = patch.bounds.y
        shapes["internalTongueWidth"] = patch.bounds.z
        shapes["internalTongueHeight"] = patch.bounds.w
        shapes["internalTongueVisible"] = 1
        shapes["internalTongueAge"] = Float(time - lastHit)
        if patch.toothEdge {
            shapes["internalTongueToothEdge"] = 1
            shapes["internalTongueUpperTeeth"] = Float(patch.upperTeeth) / 127
            shapes["internalTongueLowerTeeth"] = Float(patch.lowerTeeth) / 127
        }
        for (i, edge) in patch.profile.enumerated() {
            shapes[TongueMesh.bottomKey(i)] = edge.x
            shapes[TongueMesh.topKey(i)] = edge.y
        }
    }

    private static func skin(_ center: SIMD3<Float>, camera: FaceCamera) -> SIMD2<Float>? {
        // A single lip, blemish or shadow sample should not shift the red
        // threshold for every pixel across the mouth.
        func cheek(_ side: Float) -> SIMD2<Float>? {
            func sample(_ x: Float) -> SIMD2<Float>? {
                camera.project(center + SIMD3(side * x, 0, -0.016)).map(camera.chroma)
            }
            guard let a = sample(0.036) else { return nil }
            guard let b = sample(0.032), let c = sample(0.040) else { return a }
            return min(max(a,b), max(min(a,b),c))
        }
        guard let left = cheek(-1), let right = cheek(1) else { return nil }
        return (left + right) * 0.5
    }

    private static func redness(_ c: SIMD2<Float>, _ skin: SIMD2<Float>) -> Float {
        c.y - skin.y + 0.6 * (c.x - skin.x)
    }

    private static func interior(_ lower: SIMD3<Float>, _ upper: SIMD3<Float>, camera: FaceCamera,
                                 shapes: [String: Float], prior: Patch?) -> Evidence {
        let gap = upper.y - lower.y
        guard (0.004...0.045).contains(gap),
              let top = camera.project(upper), let bottom = camera.project(lower),
              distance(top, bottom) >= 10,
              let skin = skin((upper + lower) * 0.5, camera: camera) else { return .hidden }

        // Project a small ellipse inset from the lip edges. Restrict lateral
        // reach for pursed lips. Keep the sampling axes local to the face.
        let pursed = min(1, max(0, shapes["mouthPucker"] ?? 0, shapes["mouthFunnel"] ?? 0))
        let halfWidth: Float = 0.018 - 0.010 * pursed
        let halfHeight = gap * 0.5 - max(0.0008, gap * 0.10)
        let dx = halfWidth / Float(columns / 2), dy = halfHeight / Float(rows / 2)
        var mask = [Bool](repeating: false, count: columns * rows)
        var bright = mask
        var shadows = 0, teeth = 0, faintCore = 0
        var occluded = 0
        var background: Float = 0
        var luminance = [Float](repeating: 0, count: columns * rows)
        for row in 1..<(rows - 1) {
            let y = Float(row - rows / 2) * dy
            let t = 0.5 + y / gap
            let mid = lower + t * (upper - lower)
            for col in 1..<(columns - 1) {
                let x = Float(col - columns / 2) * dx
                guard x * x / (halfWidth * halfWidth) + y * y / (halfHeight * halfHeight) <= 1,
                      let pixel = camera.project(mid + SIMD3(x, 0, 0)) else { continue }
                let c = camera.chroma(pixel), luma = camera.luma(pixel)
                let red = redness(c, skin)
                let inPrior = prior.map {
                    abs(0.5 + x / 0.040 - $0.bounds.x) < $0.bounds.z * 0.4
                        && abs(t - $0.bounds.y) < $0.bounds.w * 0.4
                } ?? false
                if (40...205).contains(luma), (140...211).contains(c.y),
                   c.y - c.x > 12, red > 7 {
                    mask[row * columns + col] = true
                    luminance[row * columns + col] = luma
                } else if inPrior, (39...205).contains(luma), (138...211).contains(c.y),
                          c.y - c.x > 10, red > 4 {
                    faintCore += 1
                } else if luma < 76 {
                    shadows += 1
                    background += luma
                } else if abs(c.y - 128) <= 10 && abs(c.x - 128) < 21 && luma > 145 {
                    bright[row * columns + col] = true
                    teeth += 1
                    if inPrior { occluded += 1 }
                }
            }
        }
        guard shadows >= 12 || teeth >= 12 else { return .hidden }
        // A clear, resolved gap against bright teeth can remain visible with
        // very little jaw motion. Shadow alone is ambiguous at that aperture.
        let narrow = gap < (prior == nil ? 0.0075 : 0.006)
            || (shapes["jawOpen"] ?? 1) < (prior == nil ? 0.20 : 0.16)
        if narrow && teeth < 12 { return .hidden }
        let shadowMean = background / Float(max(1, shadows))
        let edgeColumns = max(4, Int((0.003 / dx).rounded(.up)))

        // Permit side-to-side motion without requiring the tongue to cross
        // the midline. A component confined to the lip rim still fails.
        var best = [Int](), bounds = SIMD4<Int>.zero, toothEdge = false
        var upperColumns: UInt64 = 0, lowerColumns: UInt64 = 0
        var component = [Int]()
        for seed in mask.indices where mask[seed] {
            component.removeAll(keepingCapacity: true)
            component.append(seed)
            mask[seed] = false
            var minX = columns, minY = rows, maxX = 0, maxY = 0, core = 0
            var upperEdge: UInt64 = 0, lowerEdge: UInt64 = 0
            var brightness: Float = 0
            var i = 0
            while i < component.count {
                let p = component[i]
                i += 1
                let x = p % columns, y = p / columns
                brightness += luminance[p]
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
                if abs(x - columns / 2) <= 13 && abs(y - rows / 2) <= 5 { core += 1 }
                // Only image-plane adjacency is measurable. Require a bright,
                // near-neutral band directly above or below this component.
                if bright[p + columns] && bright[p + 2 * columns] { upperEdge |= 1 << x }
                if bright[p - columns] && bright[p - 2 * columns] { lowerEdge |= 1 << x }
                // The surrounding row and column are always false.
                for next in [p - 1, p + 1, p - columns, p + columns] where mask[next] {
                    mask[next] = false
                    component.append(next)
                }
            }
            let width = Float(maxX - minX + 1) * dx, height = Float(maxY - minY + 1) * dy
            guard component.count > best.count, core >= 8, maxY - minY >= 2,
                  width >= 0.005, height >= 0.0018, width >= height * 0.6,
                  height / gap * distance(top, bottom) >= 3,
                  component.count * 2 >= (maxX - minX + 1) * (maxY - minY + 1) else { continue }
            // Reject scattered glints by testing for consecutive columns on
            // the same side. A dark separator breaks the shared boundary.
            for _ in 1..<edgeColumns {
                upperEdge &= upperEdge >> 1
                lowerEdge &= lowerEdge >> 1
            }
            let adjacent = upperEdge != 0 || lowerEdge != 0
            let contrast = brightness / Float(component.count) - shadowMean
            guard adjacent || (!narrow && shadows >= 12 && contrast > 13) else { continue }
            toothEdge = adjacent
            // Each surviving bit is a run start. Recover every column of
            // those runs, including the end next to a sloping tooth edge.
            upperColumns = upperEdge
            lowerColumns = lowerEdge
            for shift in 1..<edgeColumns {
                upperColumns |= upperEdge << shift
                lowerColumns |= lowerEdge << shift
            }
            bounds = [minX, minY, maxX, maxY]
            best = component
        }
        guard best.count >= 18 else {
            return faintCore >= 6 && occluded < 3 && !narrow ? .weak : .hidden
        }
        // The largest continuous run in each column excludes intervening
        // bright teeth. Do not fill across a gap between two red regions.
        for p in best { mask[p] = true }
        var profile = [SIMD2<Float>]()
        var upperTeeth: UInt8 = 0, lowerTeeth: UInt8 = 0
        for i in 0..<TongueMesh.profileCount {
            let u = Float(i) / Float(TongueMesh.profileCount - 1)
            let x = bounds.x + Int((u * Float(bounds.z - bounds.x)).rounded())
            var first = 0, count = 0, run = 0
            for y in bounds.y...bounds.w {
                run = mask[y * columns + x] ? run + 1 : 0
                if run > count {
                    count = run
                    first = y - run + 1
                }
            }
            let low = 0.5 + (Float(first - rows / 2) - 0.5) * dy / gap
            profile.append([low, low + Float(count) * dy / gap])
            // Only mark adjacency along this selected connected run.
            // A second patch in the same column can have a different edge.
            let above = (first + count) * columns + x
            let below = (first - 1) * columns + x
            if upperColumns & (1 << x) != 0, above + columns < bright.count,
               bright[above], bright[above + columns] { upperTeeth |= 1 << i }
            if lowerColumns & (1 << x) != 0, below >= columns,
               bright[below], bright[below - columns] { lowerTeeth |= 1 << i }
        }
        // Horizontal units span 40 mm. Vertical units span the current gap.
        let rect = SIMD4<Float>(0.5 + Float(bounds.x + bounds.z - columns + 1) * dx / 0.080,
                                0.5 + Float(bounds.y + bounds.w - rows + 1) * dy / (2 * gap),
                                Float(bounds.z - bounds.x + 1) * dx / 0.040,
                                Float(bounds.w - bounds.y + 1) * dy / gap)
        return .patch(Patch(bounds: rect, profile: profile, toothEdge: toothEdge,
                            upperTeeth: upperTeeth, lowerTeeth: lowerTeeth))
    }

    private struct Protrusion {
        let shape: SIMD3<Float>
        let middle: SIMD2<Float>? // center offset and half-width, in millimeters
        let tip: SIMD2<Float>?
    }

    /// Follow overlapping red runs outward from the lips, ignoring isolated
    /// spots on the chin. ARKit provides extension, never the observed X or Y.
    private static func protrusion(_ center: SIMD3<Float>, lip: Float, depth: Float,
                                   camera: FaceCamera, anchor: SIMD4<Float>?,
                                   minimumRed: Float = 9) -> Protrusion? {
        let origin = ((anchor?.x ?? 0.5) - 0.5) * 40
        // Express the observed lower edge as millimeters above the lower
        // lip. The exterior rows are two millimeters apart. A larger dark
        // break separates the two observations even if their X values agree.
        let edge = anchor.map { ($0.y - 0.5 * $0.w) * 2000 * (center.y - lip) }
        var previous = origin, halfWidth: Float = 0
        var count = 0, reach = 0
        var weight: Float = 0, sum = SIMD2<Float>.zero
        var tip: SIMD2<Float>?
        var tipAdvance = 0
        var sections = [SIMD2<Float>]()
        sections.reserveCapacity(22)
        for drop in stride(from: -4, through: 38, by: 2) {
            if count == 0, let edge, edge + Float(drop) > 2.5 { return nil }
            let row = SIMD3(center.x, lip - Float(drop) * 0.001, depth)
            guard let skin = skin(row, camera: camera) else { break }
            var start = -30, best: Float = 0, match = SIMD2<Float>.zero
            for x in stride(from: -30, through: 32, by: 2) {
                if x <= 30, let pixel = camera.project(row + SIMD3(Float(x) * 0.001, 0, 0)),
                   tissue(pixel, camera, skin, minimumRed) { continue }
                let width = Float(x - start) / 2
                let mid = Float(start + x - 2) / 2
                let shift = abs(mid - previous)
                let initial = anchor.map { min(12, width + 20 * $0.z) } ?? 17
                let allowed = count == 0 ? initial : min(8, width + halfWidth - 2)
                let score = width - 0.35 * shift
                if (4...23).contains(width), shift <= allowed, score > best {
                    best = score
                    match = [mid, width]
                }
                start = x + 2
            }
            guard best > 0 else {
                if reach >= 8, abs(previous) + halfWidth < 30 {
                    // The last row of a rounded end may be narrower than
                    // the 8 mm support required to track the broad blade.
                    let candidate = row + SIMD3(previous * 0.001, 0, 0)
                    if let pixel = visibleTip(candidate, camera: camera, skin: skin) {
                        tip = pixel
                        tipAdvance = 2
                    } else {
                        tip = visibleTip(candidate + SIMD3(0, 0.002, 0), camera: camera, skin: skin)
                    }
                }
                if count > 0 || drop >= 2 { break }
                continue
            }
            previous = match.x
            halfWidth = match.y
            sections.append(match)
            count += 1
            reach = drop
            // The lip can be the same color. Weight the observed tip more.
            let w = Float(max(1, drop))
            weight += w
            sum += w * match
        }
        guard count >= 5, reach >= 8 else { return nil }
        let mean = sum / weight
        guard mean.y >= 5, abs(mean.x) < 23 else { return nil }
        // A bent tongue's overall centroid can be well behind its tip.
        let x = tip == nil ? mean.x : previous
        let drop = Float(reach + tipAdvance)
        let shape = SIMD3(0.5 + x / 36, 0.5 + (mean.y - 15) / 12, drop / 40)
        // Samples run every 2 mm from the first connected row. Recover
        // the section at half the drop regardless of the first row's Y.
        let index = Float(count - 1) - (Float(reach) - drop * 0.5) * 0.5
        let i = Int(index)
        let a = sections[i], b = sections[i + 1]
        let middle = abs(a.x) + a.y < 30 && abs(b.x) + b.y < 30
            ? a + (b - a) * (index - Float(i)) : nil
        return Protrusion(shape: clamp(shape, min: .zero, max: SIMD3(repeating: 1)),
                          middle: middle, tip: tip)
    }

    private static func tissue(_ pixel: SIMD2<Float>, _ camera: FaceCamera,
                               _ skin: SIMD2<Float>, _ minimumRed: Float) -> Bool {
        let c = camera.chroma(pixel)
        return redness(c, skin) > minimumRed && c.y > 135 && c.y - c.x > 10
            && (35...235).contains(camera.luma(pixel))
    }

    /// An optional model can suggest a sideways tip. Locate its edge again
    /// on the current frame, using meters in the plane through the lip center.
    static func lateralTip(near offset: SIMD2<Float>, center: SIMD3<Float>,
                           camera: FaceCamera) -> SIMD2<Float>? {
        guard camera.frontal, (0.006...0.050).contains(abs(offset.x)), abs(offset.y) < 0.040,
              let skin = skin(center + SIMD3(0, offset.y, 0), camera: camera) else { return nil }
        let sign: Float = offset.x < 0 ? -1 : 1
        let outward = SIMD3<Float>(sign, 0, 0)
        for dy: Float in [0, -0.001, 0.001, -0.002, 0.002] {
            for step in stride(from: 4, through: -4, by: -1) {
                let candidate = offset + SIMD2(sign * Float(step) * 0.001, dy)
                let point = center + SIMD3(candidate, 0)
                guard candidate.x * sign > 0.004,
                      visibleTip(point, camera: camera, skin: skin, outward: outward) != nil else { continue }
                // Follow the first 8 mm of tissue, then allow the root to
                // curve as it approaches the central 28 mm of the opening.
                // An isolated patch on a cheek must not validate an old tip.
                let steps = max(4, Int(((abs(candidate.x) - 0.014) / 0.002).rounded(.up)))
                var base = point
                let supported = (1...steps).allSatisfy { i in
                    base -= outward * 0.002
                    let shifts: [Float] = i <= 4 ? [0] : [0, -0.001, 0.001, -0.002, 0.002]
                    for shift in shifts {
                        let connected = [-0.002, 0, 0.002].allSatisfy { (y: Float) in
                            guard let pixel = camera.project(base + SIMD3(0, shift + y, 0)) else { return false }
                            return tissue(pixel, camera, skin, 9)
                        }
                        if connected { base.y += shift; return true }
                    }
                    return false
                }
                if supported { return candidate }
            }
        }
        return nil
    }

    // The depth lookup needs this exposure's ray, before display smoothing.
    // The actual sample must be tissue. Both sides must be connected 2 mm
    // inward and end by 2 mm outward. This allows a rounded leading edge,
    // rejects isolated spots and never treats a frame boundary as a tip.
    private static func visibleTip(_ point: SIMD3<Float>, camera: FaceCamera,
                                   skin: SIMD2<Float>, outward: SIMD3<Float> = [0, -1, 0]) -> SIMD2<Float>? {
        guard let center = camera.project(point), tissue(center, camera, skin, 9),
              let beyond = camera.project(point + outward * 0.004),
              !tissue(beyond, camera, skin, 5) else { return nil }
        for offset: Float in [-0.002, 0, 0.002] {
            let sample = point + SIMD3(-outward.y, outward.x, 0) * offset
            guard let near = camera.project(sample - outward * 0.002),
                  let past = camera.project(sample + outward * 0.002),
                  tissue(near, camera, skin, 9), !tissue(past, camera, skin, 5) else { return nil }
        }
        return center
    }
}
#endif
