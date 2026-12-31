import simd

/// One tongue surface for both views. Image observations constrain the visible
/// outline. Depth, the bend over the lip and the underside are estimated.
struct TongueMesh {
    static let faceCount = 1220
    static let extensionThreshold: Float = 0.12
    static let profileCount = 7
    private static let tops = (0..<profileCount).map { "internalTongueTop\($0)" }
    private static let bottoms = (0..<profileCount).map { "internalTongueBottom\($0)" }
    static func topKey(_ i: Int) -> String { tops[i] }
    static func bottomKey(_ i: Int) -> String { bottoms[i] }

    enum Mode: Equatable { case hidden, interior, extended }

    private static func hasInterior(_ frame: FaceFrame) -> Bool {
        frame["internalTongueVisible"] == 1
            && (0.01...0.99).contains(frame["internalTongueX"])
            && (0.01...0.99).contains(frame["internalTongueY"])
            && (0.01...1).contains(frame["internalTongueWidth"])
            && (0.01...1).contains(frame["internalTongueHeight"])
    }

    private static func hasExterior(_ frame: FaceFrame) -> Bool {
        frame["opticalTongueVisible"] == 1 && frame.shapes["opticalTongueX"] != nil
            && frame.shapes["opticalTongueWidth"] != nil && frame["opticalTongueDrop"] > 0
    }

    static func mode(for frame: FaceFrame) -> Mode {
        guard frame.isTracked, frame.vertices.count == faceCount,
              (0.003...0.050).contains(abs(frame.vertices[24].y - frame.vertices[25].y)),
              frame["mouthOccluded"] == 0, frame["mouthClose"] < 0.65 else { return .hidden }
        if hasExterior(frame) { return .extended }
        // A raw coefficient alone cannot displace a confirmed interior surface.
        if hasInterior(frame) { return .interior }
        let amount = frame["tongueOut"]
        return amount > extensionThreshold && amount <= 1 ? .extended : .hidden
    }

    // Each cross section has a dorsal and a ventral edge. Close the final
    // section with a single vertex to avoid collapsed triangles at the tip.
    static let rings = 14
    static let exitRow = 4, middleRow = 10
    static let columns = 2 * profileCount - 1
    static let sides = 2 * columns
    static func progress(at index: Int) -> Float { Float(index / sides) / Float(rings) }
    static let triangles: [UInt16] = {
        var result = [UInt16]()
        for row in 0..<rings {
            for i in 0..<sides {
                let a = UInt16(row * sides + i)
                let b = UInt16(row * sides + (i + 1) % sides)
                if row == rings - 1 {
                    result += [a, b, UInt16(rings * sides)]
                } else {
                    let c = a + UInt16(sides), d = b + UInt16(sides)
                    result += [a, b, c, b, d, c]
                }
            }
        }
        return result
    }()

    /// Fractions of the current lip gap, left to right in face space. The
    /// bounding box supplies a rounded fallback for frames without profiles.
    private static func profile(_ frame: FaceFrame, gap: Float, observed: Bool) -> [SIMD2<Float>] {
        let y = observed ? frame["internalTongueY"] : min(0.5, 0.0065 / gap)
        let half = observed ? frame["internalTongueHeight"] * 0.5 : y * 0.78
        let samples: [SIMD2<Float>] = (0..<profileCount).map { i in
            if observed, let low = frame.shapes[bottomKey(i)], let high = frame.shapes[topKey(i)],
               low >= 0, high <= 1, high - low > 0.005 {
                return [max(0.005, low), min(0.995, high)]
            }
            let u = Float(i) * 2 / Float(profileCount - 1) - 1
            let h = half * sqrt(1 - 0.92 * u * u)
            return [max(0.005, y - h), min(0.995, y + h)]
        }
        guard observed else { return samples }
        let pitch = 0.040 * frame["internalTongueWidth"] / Float(profileCount - 1)
        return condition(samples, step: pitch / gap, frame: frame)
    }

    /// Fit the displayed contour only. A single segmented column can jump
    /// from the tongue to the lip and create a spike through the aperture.
    /// Measure roughness in units of the horizontal sample spacing so the
    /// same lip-gap fraction is treated differently in a wide-open mouth.
    private static func condition(_ source: [SIMD2<Float>], step: Float, frame: FaceFrame) -> [SIMD2<Float>] {
        var roughness = SIMD2<Float>.zero
        for i in 1..<(profileCount - 1) {
            let expected = 0.5 * (source[i-1] + source[i+1])
            roughness = max(roughness, abs(source[i] - expected))
        }
        // A reflected binomial filter suppresses alternating columns.
        // Smooth edges, including a steady unilateral lift, pass unchanged.
        let gain = simd_smoothstep(SIMD2(repeating: 0.5), SIMD2(repeating: 1.1), roughness / step)
        var fit = source
        if gain != .zero {
            for _ in 0..<4 {
                let prior = fit
                for i in fit.indices {
                    let a = prior[i == 0 ? 1 : i - 1]
                    let b = prior[i == profileCount - 1 ? i - 1 : i + 1]
                    fit[i] += 0.25 * gain * (a + b - 2 * prior[i])
                }
            }
            // Avoid a squared-off tongue root if the filter had to average
            // several strong oscillations. Leave clean edge samples alone.
            for i in fit.indices {
                let u = Float(i) * 2 / Float(profileCount - 1) - 1
                let roll = min(0.7 * step, (fit[i].y - fit[i].x) * 0.35)
                fit[i] += SIMD2<Float>(1, -1) * gain * gain * (roll * u * u * u * u)
            }
        }
        // Bound slope and second difference together. Scaling about the
        // mean preserves each edge's average height and side-to-side sign.
        var limit = SIMD2<Float>(repeating: 1)
        for i in 1..<profileCount {
            let slope = fit[i] - fit[i-1]
            limit = max(limit, abs(slope) / (1.25 * step))
            if i > 1 { limit = max(limit, abs(slope - (fit[i-1] - fit[i-2])) / step) }
        }
        let mean = fit.reduce(.zero, +) / Float(profileCount)
        for i in fit.indices { fit[i] = mean + (fit[i] - mean) / limit }

        // Visible teeth are one-sided limits. Held samples have no fresh
        // mask and old packets had only a flag. Avoid expanding either edge.
        let upper = UInt8(exactly: (frame["internalTongueUpperTeeth"] * 127).rounded()) ?? 0
        let lower = UInt8(exactly: (frame["internalTongueLowerTeeth"] * 127).rounded()) ?? 0
        let protectBoth = upper == 0 && lower == 0 &&
            (frame["internalTongueToothEdge"] > 0 || frame["internalTongueAge"] > 0)
        for i in fit.indices where protectBoth || ((upper | lower) & (1 << i)) != 0 {
            for j in fit.indices {
                let offset = Float(abs(i - j)) * 1.25 * step
                if protectBoth || upper & (1 << i) != 0 { fit[j].y = min(fit[j].y, source[i].y + offset) }
                if protectBoth || lower & (1 << i) != 0 { fit[j].x = max(fit[j].x, source[i].x - offset) }
            }
        }
        for i in fit.indices where fit[i].y - fit[i].x < 0.005 {
            // Inconsistent neighbors cannot collapse a resolved section.
            fit[i] = source[i]
        }
        return fit
    }

    static func points(for frame: FaceFrame) -> [SIMD3<Float>] {
        let mode = mode(for: frame)
        guard mode != .hidden else { return [] }
        let a = frame.vertices[24], b = frame.vertices[25]
        let lower = a.y < b.y ? a : b, upper = a.y < b.y ? b : a
        let gap = upper.y - lower.y
        let inside = hasInterior(frame)
        let outline = profile(frame, gap: gap, observed: inside)
        let amount: Float = mode == .interior ? 0 : simd_clamp(frame["tongueOut"], 0, 1)
        let outside = hasExterior(frame)
        let x = frame.shapes["tongueTipX"].map { ($0 - 0.5) * 0.10 } ?? (frame["opticalTongueX"] - 0.5) * 0.036
        let tipX = outside ? simd_clamp(x, -0.045, 0.045) : 0
        let width = outside ? 0.009 + 0.012 * frame["opticalTongueWidth"] : 0.010 + 0.006 * amount
        let y = frame.shapes["tongueTipY"].map { (0.5 - $0) * 0.10 } ?? frame["opticalTongueDrop"] * 0.040
        let drop = outside ? simd_clamp(y, -0.010, 0.045) : 0.024 * amount * amount
        let rootX = inside ? (frame["internalTongueX"] - 0.5) * 0.040 : 0
        let rootWidth = inside ? frame["internalTongueWidth"] * 0.020 : min(0.012, width)

        // Advance through the aperture before bending. With simultaneous
        // evidence the profile remains on the root as the tip comes forward.
        let rear = min(lower.z, upper.z)
        let start = rear - 0.011
        let exit = max(lower.z, upper.z) + 0.003
        let reach = 0.008 + 0.014 * amount
        // Keep the sweep parameter and cross sections independent of depth.
        // A measured reach can then change Z without moving any image edge.
        let measured = frame["tongueReach"] * 0.050
        let tipDepth = outside && (0.003...0.045).contains(measured) ? measured : reach
        // Optical reach is already observed beyond the lower lip, even when
        // the ARKit coefficient lags on entry or drops early on retraction.
        let blend: Float = outside ? 1 : simd_smoothstep(extensionThreshold, 0.40, amount)
        let front = simd_mix(rear - 0.003, exit + reach, blend)
        let tipBend = simd_clamp((front - exit) / reach, 0, 1)
        let rolled = simd_smoothstep(0.25, 0.75, tipBend)
        let central = outline[profileCount / 2]
        let level = gap * (central.x + central.y) * 0.5
        let descent = level + drop
        let lateral = tipX - rootX
        let travel = length(SIMD2(lateral, descent))
        // For a side sweep the blade turns in the image plane. Otherwise
        // every section stays parallel to its path and the tip looks flat.
        // A measured horizontal section already describes the projected
        // width. In that case leave its orientation in sensor coordinates.
        let middle = middleSection(frame, enabled: outside && drop >= 0.008)
        let side = middle == nil && outside ? simd_smoothstep(0.30, 0.90, abs(lateral) / max(0.001, travel)) : 0
        let angle = side * atan2(lateral, max(0.001, descent))
        let cap = simd_clamp(width / max(0.01, travel), 0.25, 0.8)
        let middleBend: Float = middle == nil ? 0.7 : sqrt((level + 0.5 * drop) / descent)
        var points = [SIMD3<Float>]()
        points.reserveCapacity(rings * sides + 1)
        for row in 0...rings {
            // More sections near the tip keep the curved end rounded even
            // when it reaches several centimeters below the bottom lip.
            let t = sin(Float(row) * (.pi / 2) / Float(rings))
            let z = outside ? sectionDepth(row, start: start, exit: exit, reach: reach, middle: middleBend)
                            : simd_mix(start, front, t)
            let bend = simd_clamp((z - exit) / reach, 0, 1)
            let forward = tipDepth * bend * (2 - bend)
            let advance = simd_smoothstep(0, 1, bend)
            let progress = bend * bend
            let turn = angle * simd_smoothstep(0, 0.78, bend)
            let across = SIMD2(cos(turn), sin(turn))
            let normal: SIMD2<Float> = bend == 0 ? [1,0] : normalize(SIMD2(reach * (1 - bend), max(0.001, travel) * bend))
            var centerX = simd_mix(rootX, tipX, progress)
            var halfWidth = simd_mix(rootWidth, width * (1 - 0.36 * side), simd_smoothstep(0, 0.55, bend))
            let fraction = bend / max(0.001, tipBend)
            var capPhase = max(0, 1 - (1 - fraction * fraction) / cap)
            if let middle {
                // Pin a ring to the observed cross section halfway *below*
                // the lower lip. The mouth center is above this origin.
                let at = middleBend * middleBend
                let weight = progress < at ? simd_smoothstep(0, at, progress)
                    : 1 - simd_smoothstep(at, 1, progress)
                centerX += weight * (middle.x - simd_mix(rootX, tipX, at))
                halfWidth = simd_mix(rootWidth, middle.y, simd_smoothstep(0, middleBend, bend))
                capPhase = max(0, (progress - at) / (1 - at))
            }
            let end = simd_mix(t, min(1, capPhase), rolled)
            let taper = row == rings ? 0 : sqrt(max(0, 1 - end * end))
            for i in 0..<(row == rings ? 1 : sides) {
                let top = i < columns
                let j = top ? columns - i - 1 : i - columns
                let u = Float(j) * 2 / Float(columns - 1) - 1
                let x = u * taper
                let coordinate = (x + 1) * 0.5 * Float(profileCount - 1)
                let k = min(Int(coordinate), profileCount - 2)
                let edges = outline[k] + (outline[k + 1] - outline[k]) * (coordinate - Float(k))
                let mid = (edges.y + edges.x) * 0.5
                let thickness = simd_mix((edges.y - edges.x) * 0.5 * gap, 0.005 * sqrt(1 - 0.92 * u * u), advance)
                // Recess the modeled midline within the exposed dorsal
                // surface. Preserve the fitted outline inside the mouth.
                let groove: Float = top ? 0.0009 * exp(-24 * u * u) * advance : 0
                // A recessed cap follows an elliptical section. The ratio
                // is one on the observed outline and rounds off the sides
                // approaching the front without pinching the center.
                let arc = sqrt((1 - 0.98 * u * u) / (1 - 0.98 * x * x))
                let h = ((top ? 1 : -1) * thickness - groove) * taper * simd_mix(arc, 1, rolled)
                let lift = h * normal.x
                let vertical = (gap * mid - level) * (1 - progress) + lift
                let shift = across * (halfWidth * x) + SIMD2(-across.y, across.x) * vertical
                let lipX = simd_mix(lower.x, upper.x, simd_clamp(mid + lift / gap, 0, 1))
                let px = simd_mix(lipX, (lower.x + upper.x) * 0.5, advance) + centerX + shift.x
                let y = lower.y + level - descent * progress + shift.y
                // A short measured reach must not fold the underside back
                // through the lower lip as it rounds the edge.
                let pz = bend > 0 ? exit + max(-0.001, forward + h * normal.y) : z
                points.append([px, y, pz])
            }
        }
        return points
    }

    private static func middleSection(_ frame: FaceFrame, enabled: Bool) -> SIMD2<Float>? {
        guard enabled, let x = frame.shapes["tongueMidX"], let w = frame.shapes["tongueMidWidth"],
              (0.15...0.85).contains(x), (0.1...0.8).contains(w) else { return nil }
        return [(x - 0.5) * 0.100, w * 0.030]
    }

    private static func sectionDepth(_ row: Int, start: Float, exit: Float, reach: Float, middle: Float) -> Float {
        if row <= exitRow { return simd_mix(start, exit, Float(row) / Float(exitRow)) }
        if row <= middleRow {
            return exit + reach * middle * Float(row - exitRow) / Float(middleRow - exitRow)
        }
        let s = Float(row - middleRow) / Float(rings - middleRow)
        return exit + reach * simd_mix(middle, 1, sin(.pi * 0.5 * s))
    }
}
