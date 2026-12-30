import Accelerate
import Foundation

/// A fixed-duration summary of the final encoder states. These are sensitive
/// speaker features, even though the original pixels are absent.
struct VisualSignature: Codable, Sendable {
    fileprivate static let bins = 24
    fileprivate static let width = 768
    fileprivate let frameCount: Int
    fileprivate let vectors: [Float]

    // Store one signed byte per feature. Cosine comparison discards each row's
    // scale, so a separately stored quantization table is unnecessary.
    private struct Packet: Codable {
        let frames: Int
        let samplesV1: Data
    }

    init?(states: [Float]) {
        let width = Self.width, bins = Self.bins
        let count = states.count / width
        guard (5...375).contains(count), states.count == count * width,
              states.allSatisfy(\.isFinite) else { return nil }
        // Fractional overlap with each equal-duration bin keeps timing stable
        // even for short clips and frame counts not divisible by 24.
        var pooled = [Float](repeating: 0, count: bins * width)
        var average = [Float](repeating: 0, count: width)
        for frame in 0..<count {
            let start = frame * bins, end = start + bins
            for bin in (start / count)...((end - 1) / count) {
                let overlap = min(end, (bin + 1) * count) - max(start, bin * count)
                let weight = Float(overlap) / Float(count)
                for k in 0..<width {
                    let value = states[frame * width + k] * weight
                    pooled[bin * width + k] += value
                    average[k] += value / Float(bins)
                }
            }
        }
        // Reduce the shared speaker/background component without erasing
        // static viseme differences. Discard flat sequences before matching.
        var movement: Float = 0, energy: Float = 0
        for i in pooled.indices {
            let value = pooled[i], mean = average[i % width]
            energy += value * value
            movement += (value - mean) * (value - mean)
            pooled[i] = value - 0.5 * mean
        }
        guard energy.isFinite, movement.isFinite, movement > 0.03 * energy,
              Self.normalize(&pooled) else { return nil }
        vectors = pooled
        frameCount = count
    }

    private static func normalize(_ values: inout [Float]) -> Bool {
        for start in stride(from: 0, to: values.count, by: width) {
            let row = start..<(start + width)
            let norm = vDSP.sumOfSquares(values[row]).squareRoot()
            guard norm.isFinite, norm > 1e-8 else { return false }
            for i in row { values[i] /= norm }
        }
        return true
    }

    func encode(to encoder: Encoder) throws {
        var bytes = Data(capacity: vectors.count)
        for start in stride(from: 0, to: vectors.count, by: Self.width) {
            let row = vectors[start..<(start + Self.width)]
            let peak = vDSP.maximumMagnitude(row)
            for value in row {
                bytes.append(UInt8((value / peak * 127).rounded() + 128))
            }
        }
        try Packet(frames: frameCount, samplesV1: bytes).encode(to: encoder)
    }

    init(from decoder: Decoder) throws {
        let packet = try Packet(from: decoder)
        guard (5...375).contains(packet.frames), packet.samplesV1.count == Self.bins * Self.width else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Invalid visual signature size"))
        }
        var values = packet.samplesV1.map { Float($0) - 128 }
        guard Self.normalize(&values) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Empty visual signature row"))
        }
        frameCount = packet.frames
        vectors = values
    }
}

enum VisualPhraseMatcher {
    // Neighboring recordings often differ by just a short word. An exact
    // alternative or even a perfect motion match must not outweigh that risk.
    private static let protectedWords: Set<String> = [
        "no", "not", "never", "none", "without", "cannot", "cant", "dont", "wont",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
        "eighty", "ninety", "hundred", "thousand", "million", "billion", "trillion",
        "half", "quarter", "minus", "negative", "percent"
    ]

    static func markers(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .filter { protectedWords.contains(String($0)) || $0.hasSuffix("n't") || $0.contains(where: \.isNumber) }
            .map(String.init)
    }

    /// Banded dynamic time warping. Diagonal moves consume two bins and other
    /// moves consume one, so every path has the same total weight. Squaring
    /// local cosine distances makes a differing word harder to hide in a long
    /// shared prefix. A small cost for stretching discourages degenerate paths.
    static func similarity(_ a: VisualSignature, _ b: VisualSignature) -> Float {
        let n = VisualSignature.bins, width = VisualSignature.width
        return a.vectors.withUnsafeBufferPointer { lhs in
            b.vectors.withUnsafeBufferPointer { rhs in
                var last = [Float](repeating: .infinity, count: n + 1)
                var row = last
                last[0] = 0
                for i in 1...n {
                    let low = max(1, i - n / 4), high = min(n, i + n / 4)
                    row[low - 1] = .infinity
                    for j in low...high {
                        var dot: Float = 0
                        vDSP_dotpr(lhs.baseAddress! + (i - 1) * width, 1,
                                   rhs.baseAddress! + (j - 1) * width, 1, &dot, vDSP_Length(width))
                        let distance = max(0, 1 - dot)
                        let cost = distance * distance
                        row[j] = min(last[j - 1] + 2 * cost, min(last[j], row[j - 1]) + cost + 0.03)
                    }
                    swap(&last, &row)
                }
                return 1 - (last[n] / Float(2 * n)).squareRoot()
            }
        }
    }

    // Short aligned clips give less context than sentences. Require two
    // distinct recordings of a multiword name to agree, at similar speeds,
    // and a clear lead over the nearest conflicting example.
    static func repeatedName(_ query: VisualSignature,
                             examples: [(signature: VisualSignature, phrase: String)]) -> String? {
        let names = Set(examples.compactMap { PersonalNames.name(in: $0.phrase)?.lowercased() })
        guard query.frameCount >= 16, !names.isEmpty else { return nil }
        let candidates = examples.compactMap { entry -> (String, Float)? in
            let duration = Float(min(query.frameCount, entry.signature.frameCount)) /
                           Float(max(query.frameCount, entry.signature.frameCount))
            guard duration >= 0.64 else { return nil }
            return (entry.phrase, similarity(query, entry.signature))
        }.sorted { $0.1 > $1.1 }
        guard let first = candidates.first, first.1 >= 0.62, first.0.contains(" "),
              names.contains(first.0.lowercased()) else { return nil }
        let votes = candidates.filter { $0.0.lowercased() == first.0.lowercased() }
        guard votes.count >= 2, votes[1].1 >= 0.54 else { return nil }
        if let rival = candidates.first(where: { $0.0.lowercased() != first.0.lowercased() }),
           rival.1 > first.1 - 0.065 { return nil }
        return first.0
    }

    struct Neighbor {
        let phrase: String
        let score: Float
        let ratio: Float
    }

    typealias Evidence = (_ saved: String, _ top: String) -> (cost: Double, gap: Double)?

    private static func key(_ phrase: String) -> String {
        phrase.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func ranked(_ query: VisualSignature,
                       examples: [(signature: VisualSignature, phrase: String)]) -> [Neighbor] {
        // Count a repeated label once, even if it has many recorded takes.
        var best: [String: Neighbor] = [:]
        for (sample, phrase) in examples {
            let label = key(phrase)
            let ratio = Float(min(query.frameCount, sample.frameCount)) /
                        Float(max(query.frameCount, sample.frameCount))
            guard !label.isEmpty, phrase.count <= 240, ratio >= 0.6 else { continue }
            let score = similarity(query, sample)
            if score > (best[label]?.score ?? -.infinity) {
                best[label] = Neighbor(phrase: phrase, score: score, ratio: ratio)
            }
        }
        return best.values.sorted { $0.score > $1.score }
    }

    static func match(_ query: VisualSignature,
                      examples: [(signature: VisualSignature, phrase: String)],
                      candidates: [String]) -> String? {
        match(ranked(query, examples: examples), frames: query.frameCount, candidates: candidates)
    }

    static func match(_ neighbors: [Neighbor], frames: Int, candidates: [String]) -> String? {
        guard let winner = neighbors.first else { return nil }
        let runnerUp = neighbors.dropFirst().first?.score ?? -.infinity
        let supported = candidates.contains { key($0) == key(winner.phrase) }
        let minimum: Float = frames < 16 ? 0.88 : (supported ? 0.72 : 0.76)
        guard winner.score >= minimum, winner.score - runnerUp >= 0.055,
              markers(candidates.first ?? "") == markers(winner.phrase),
              !PersonalNames.unconfirmedReference(in: winner.phrase, top: candidates.first ?? "")
        else { return nil }
        return winner.phrase
    }

    // A single insertion, deletion or substitution can reverse the intent.
    // Don't generalize moderate matches across minimal pairs.
    private static func singleEdit(_ lhs: [Substring], _ rhs: [Substring]) -> Bool {
        guard abs(lhs.count - rhs.count) <= 1 else { return false }
        if lhs.count > rhs.count { return singleEdit(rhs, lhs) }
        let start = zip(lhs, rhs).prefix { $0 == $1 }.count
        if start == lhs.count { return lhs.count != rhs.count }
        let consumed = start + (lhs.count == rhs.count ? 1 : 0)
        return lhs.dropFirst(consumed).elementsEqual(rhs.dropFirst(start + 1))
    }

    /// Run exactly one forced comparison, only when a whole, explicitly saved
    /// sentence is visually plausible. A weaker match can only be offered for
    /// manual selection and is kept out of the cleanup and insertion paths.
    static func recover(_ neighbors: [Neighbor], frames: Int, top: String, alternatives: [String] = [],
                        evidence: Evidence) -> (phrase: String, automatic: Bool)? {
        guard frames >= 24, let winner = neighbors.first, winner.score >= 0.48,
              winner.ratio >= 0.68, markers(top) == markers(winner.phrase) else { return nil }
        let saved = key(winner.phrase), current = key(top)
        let words = saved.split(separator: " ")
        guard !current.isEmpty, saved != current, (3...24).contains(words.count),
              !singleEdit(words, current.split(separator: " ")),
              ![current, saved].contains(where: { $0.contains("my name is ") }),
              let (cost, gap) = evidence(winner.phrase, top), cost.isFinite, gap.isFinite
        else { return nil }
        let margin = winner.score - (neighbors.dropFirst().first?.score ?? winner.score)
        let strongFrameSupport = cost <= 3.5
        let absolute = winner.score >= 0.58 && strongFrameSupport && gap <= 2.5 &&
                       (neighbors.count == 1 || margin >= 0.08)
        // A large lead can also mean that all the other saved phrases are
        // unrelated. Require absolute visual and frame evidence as well.
        let relative = neighbors.count >= 6 && winner.score >= 0.53 && margin >= 0.125 &&
                       cost <= 4.7 && gap <= 3.5
        if absolute || relative {
            // With a short phrase, changing one word changes at least a
            // quarter of the message. A near miss in *any* beam may also
            // be deliberate. Keep these in the editor regardless of cost.
            let conflict = alternatives.contains { singleEdit(words, key($0).split(separator: " ")) }
            guard words.count >= 5, !conflict,
                  !PersonalNames.unconfirmedReference(in: winner.phrase, top: top)
            else { return (winner.phrase, false) }
            if !strongFrameSupport && margin < 0.15 {
                // Five unrelated recordings can give a wrong phrase a
                // narrow lead. If both signals are marginal, require a
                // four-character word from this hold before inserting.
                let anchors = Set(words.filter { $0.count >= 4 })
                let supported = ([top] + alternatives.prefix(2)).contains { line in
                    key(line).split(separator: " ").contains(where: anchors.contains)
                }
                return (winner.phrase, supported)
            }
            return (winner.phrase, true)
        }
        if (margin >= 0.10 && cost <= 6) ||
            (winner.score >= 0.60 && cost <= 5 && (neighbors.count == 1 || margin >= 0.055)) {
            return (winner.phrase, false)
        }
        return nil
    }
}

extension VisualPhraseMatcher {
    /// A second chance for a phrase from a different session. This is strictly
    /// an editing suggestion. It cannot displace the transcript or enter cleanup.
    static func suggestion(_ query: VisualSignature,
                           examples: [(signature: VisualSignature, phrase: String)],
                           candidates: [String]) -> String? {
        guard query.frameCount >= 24, let top = candidates.first, !top.isEmpty else { return nil }
        func words(_ phrase: String) -> [String] {
            phrase.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let best = words(top)
        guard best.count >= 3 else { return nil }
        var ranked = [String: (phrase: String, score: Float)]()
        for (sample, phrase) in examples where phrase.count <= 240 {
            guard Float(min(query.frameCount,sample.frameCount)) >=
                  0.68 * Float(max(query.frameCount,sample.frameCount)) else { continue }
            let key = words(phrase).joined(separator: " ")
            let value = similarity(query,sample)
            if ranked[key]?.score ?? -.infinity < value { ranked[key] = (phrase,value) }
        }
        let ordered = ranked.values.sorted { $0.score > $1.score }
        guard let match = ordered.first, match.score >= 0.60,
              ordered.count == 1 || match.score - ordered[1].score >= 0.11 else { return nil }
        let target = words(match.phrase)
        guard best != target, target.count >= 3, target.count <= 60 else { return nil }
        // Don't bring back a saved payment, quantity, negation or introduction
        // on the strength of a shared sentence template.
        let fragments: Set<String> = ["don","can","won","shouldn","wouldn","couldn","didn",
                                      "isn","aren","wasn","hasn","haven","t"]
        guard markers(top) == markers(match.phrase),
              best.filter(fragments.contains) == target.filter(fragments.contains),
              PersonalNames.name(in: top) == nil,
              PersonalNames.name(in: match.phrase) == nil else { return nil }
        if candidates.dropFirst().contains(where: { words($0) == target }) { return match.phrase }
        // A single changed word may be the entire point of the new message.
        if best.count == target.count && zip(best,target).filter({ $0 != $1 }).count == 1 { return nil }
        guard target.count >= 6 else { return nil }
        // Look for ordered evidence at separate locations on a single path.
        for text in candidates.prefix(3) {
            let line = words(text)
            guard line.count * 2 >= target.count, line.count <= target.count * 2 else { continue }
            let first = Set(target.prefix((target.count+1)/2).filter { $0.count >= 4 })
            let last = Set(target.suffix(target.count/2).filter { $0.count >= 4 })
            if let i = line.firstIndex(where: first.contains),
               line[(i+1)...].contains(where: { $0 != line[i] && last.contains($0) }) {
                return match.phrase
            }
        }
        return nil
    }
}
