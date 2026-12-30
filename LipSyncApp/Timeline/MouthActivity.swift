import Foundation

/// Motion inside an aligned 88 × 88 mouth crop, for visual feedback only.
/// Compare three central patches after subtracting common exposure changes.
/// This measures visible detail, including teeth or tongue when exposed. It
/// cannot identify a hidden tongue, and it never gates or drops decoder input.
struct MouthActivity {
    private var previous: Data?
    private(set) var levels: [Double] = [0, 0, 0]

    mutating func update(_ frame: Data) {
        guard frame.count == 88 * 88 else { self = MouthActivity(); return }
        defer { previous = frame }
        guard let previous else { return }
        frame.withUnsafeBytes { current in
            previous.withUnsafeBytes { prior in
                let a = current.bindMemory(to: UInt8.self)
                let b = prior.bindMemory(to: UInt8.self)
                for patch in 0..<3 {
                    var sum = 0, squares = 0
                    for row in 38..<50 {
                        let start = row * 88 + 29 + patch * 10
                        for index in start..<(start+10) {
                            let delta = Int(a[index]) - Int(b[index])
                            sum += delta
                            squares += delta * delta
                        }
                    }
                    let mean = Double(sum) / 120
                    let deviation = max(0, Double(squares)/120 - mean*mean).squareRoot()
                    levels[patch] = max(levels[patch] * 0.65, min(1, max(0, (deviation - 2) / 24)))
                }
            }
        }
    }
}

/// A frozen camera feed can still get very confident words from both heads.
/// Only reject a hold if *every* frame looks like the first, apart from a
/// common brightness offset and a little sensor noise. No average-motion or
/// duration threshold: one distinct pose is enough to allow recognition.
enum FrozenMouth {
    static func detected(_ frames: [Data]) -> Bool {
        guard frames.count >= 5, frames.allSatisfy({ $0.count == 88 * 88 }),
              let first = frames.first else { return false }
        // RMS change of the 24 block means, in eight-bit luma levels.
        // Two frames with independent pixel noise of σ=1.5 differ by about
        // 0.27 levels per block. Allow just half a level to protect dim clips.
        let count = 24
        let limit = count * count * 32 * 32  // (64 pixels × 0.5 levels)²
        return first.withUnsafeBytes { reference in
            let a = reference.bindMemory(to: UInt8.self)
            for frame in frames.dropFirst() {
                let changed = frame.withUnsafeBytes { bytes in
                    let b = bytes.bindMemory(to: UInt8.self)
                    var sum = 0, squares = 0
                    for y in stride(from: 28, to: 60, by: 8) {
                        for x in stride(from: 20, to: 68, by: 8) {
                            var delta = 0
                            for row in y..<(y + 8) {
                                let start = row * 88 + x
                                for i in start..<(start + 8) { delta += Int(b[i]) - Int(a[i]) }
                            }
                            sum += delta
                            squares += delta * delta
                        }
                    }
                    // n * sum(d²) - sum(d)² cancels a global exposure shift.
                    return count * squares - sum * sum > limit
                }
                if changed { return false }
            }
            return true
        }
    }
}

/// Evidence of very little shape change across an entire hold at 25 Hz.
/// Require independent decoder evidence before suppressing speech. A single
/// distinct pose, low-contrast frame or malformed crop vetoes this signal.
/// See server/prime/quiet_motion.py for the public development experiment.
enum QuietHold {
    static func detected(_ frames: [Data]) -> Bool {
        guard (25...375).contains(frames.count) else { return false }
        var history = Array(repeating: [Double](repeating: 0, count: 10 * 14), count: 5)
        for (index, frame) in frames.enumerated() {
            let current = index % 5
            guard frame.count == 88 * 88, normalize(frame, into: &history[current]) else { return false }
            // Compare 40 and 160 ms apart. Adjacent frames catch periodic
            // changes that comparing every fourth frame alone would miss.
            if index >= 1, !quiet(history[(index - 1) % 5], history[current]) { return false }
            if index >= 4, !quiet(history[(index - 4) % 5], history[current]) { return false }
        }
        return true
    }

    /// Each grid cell sums 4 × 4 pixels. Normalize the central 12 × 8 cells
    /// and their one-cell halo using only the center's mean and contrast.
    private static func normalize(_ frame: Data, into grid: inout [Double]) -> Bool {
        frame.withUnsafeBytes { bytes in
            let pixels = bytes.bindMemory(to: UInt8.self)
            var sum = 0, squares = 0
            for y in 0..<10 {
                for x in 0..<14 {
                    let start = (24 + 4 * y) * 88 + 16 + 4 * x
                    var cell = 0
                    for row in 0..<4 {
                        let i = start + row * 88
                        cell += Int(pixels[i]) + Int(pixels[i+1]) + Int(pixels[i+2]) + Int(pixels[i+3])
                    }
                    grid[y * 14 + x] = Double(cell)
                    if (1...8).contains(y), (1...12).contains(x) {
                        sum += cell
                        squares += cell * cell
                    }
                }
            }
            // n² times the variance of cell sums. Require SD ≥ 4 luma levels.
            let n = 12 * 8, minimum = n * 16 * 4
            let variance = n * squares - sum * sum
            guard variance >= minimum * minimum else { return false }
            let scale = 1 / Double(variance).squareRoot()
            for i in grid.indices {
                grid[i] = (Double(n) * grid[i] - Double(sum)) * scale
            }
            return true
        }
    }

    /// Fit one shared translation to the difference using centered spatial
    /// gradients of the pair midpoint. The remaining RMS includes a small
    /// penalty on the shift so that weak gradients cannot explain much motion.
    private static func quiet(_ a: [Double], _ b: [Double]) -> Bool {
        var sx = 0.0, sy = 0.0, sd = 0.0
        var xx = 0.0, xy = 0.0, yy = 0.0, xd = 0.0, yd = 0.0, dd = 0.0
        for row in 1...8 {
            for column in 1...12 {
                let i = row * 14 + column
                let x = (a[i+1] + b[i+1] - a[i-1] - b[i-1]) * 0.25
                let y = (a[i+14] + b[i+14] - a[i-14] - b[i-14]) * 0.25
                let d = b[i] - a[i]
                sx += x
                sy += y
                sd += d
                xx += x * x
                xy += x * y
                yy += y * y
                xd += x * d
                yd += y * d
                dd += d * d
            }
        }
        // Center the gradients and solve the regularized 2 × 2 normal equations.
        let n = 96.0
        let u = (xd - sx * sd / n) / n, v = (yd - sy * sd / n) / n
        let h = (xx - sx * sx / n) / n + 0.001
        let k = (xy - sx * sy / n) / n
        let l = (yy - sy * sy / n) / n + 0.001
        let explained = (l * u * u + h * v * v - 2 * k * u * v) / (h * l - k * k)
        return dd / n - explained < 0.18 * 0.18
    }
}
