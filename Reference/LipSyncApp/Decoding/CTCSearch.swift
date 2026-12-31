import Foundation

/// Auto-AVSR's frame-major CTC logits. Blank is 0, EOS is the last column.
/// Preview takes the best alignment. The final pass sums alignments that
/// collapse to the same token prefix, keeping blank and nonblank endings apart.
enum CTCSearch {
    private static let beamWidth = 12
    private static let symbolsPerFrame = 12

    private struct Score {
        var blank = 0.0
        var nonblank = 0.0
        var total: Double { blank + nonblank }
    }

    private static func text(_ ids: some Sequence<Int>, tokens: [String]) -> String {
        let pieces = ids.map { tokens[$0] }.joined()
        let words = pieces.split(separator: "▁").joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return words.prefix(1).uppercased() + words.dropFirst().lowercased()
    }

    static func decode(logits: [Float], frameCount: Int, tokens: [String], preview: Bool) -> [String] {
        let width = tokens.count
        guard width > 2, frameCount > 0, logits.count.isMultiple(of: width),
              logits.count / width == frameCount else { return [] }
        let labels = (1..<(width - 1)).filter { !tokens[$0].isEmpty && !tokens[$0].hasPrefix("<") }

        if preview {
            var last = 0
            var prefix = [Int]()
            for base in stride(from: 0, to: logits.count, by: width) {
                var best = 0
                for id in labels where logits[base + id] > logits[base + best] { best = id }
                guard logits[base + best].isFinite else { return [] }
                if best != 0 && best != last { prefix.append(best) }
                last = best
            }
            let line = text(prefix, tokens: tokens)
            return line.isEmpty ? [] : [line]
        }

        var beam: [(prefix: [Int], score: Score)] = [([], Score(blank: 1))]
        var top = [Int]()
        top.reserveCapacity(symbolsPerFrame + 1)
        var next = [[Int]: Score](minimumCapacity: beamWidth * (symbolsPerFrame + 1))

        var hasSignal = false
        for base in stride(from: 0, to: logits.count, by: width) {
            if !hasSignal { hasSignal = labels.contains { logits[base + $0] != logits[base] } }
            // A bounded insertion list avoids sorting the entire ~5k vocabulary.
            top.removeAll(keepingCapacity: true)
            var threshold = -Float.infinity
            for id in labels {
                let value = logits[base + id]
                guard value > threshold else { continue }
                var position = top.count
                while position > 0 && value > logits[base + top[position - 1]] {
                    position -= 1
                }
                top.insert(id, at: position)
                if top.count > symbolsPerFrame { top.removeLast() }
                if top.count == symbolsPerFrame { threshold = logits[base + top[symbolsPerFrame - 1]] }
            }

            // All paths consume one logit per frame. The softmax denominator
            // is therefore common to all paths and can be dropped.
            let peak = max(logits[base], logits[base + (top.first ?? 0)])
            guard peak.isFinite else { return [] }
            let blank = exp(Double(logits[base]) - Double(peak))
            let candidates = top.map { ($0, exp(Double(logits[base + $0]) - Double(peak))) }

            next.removeAll(keepingCapacity: true)
            for (prefix, score) in beam {
                if blank > 0 { next[prefix, default: Score()].blank += score.total * blank }
                if let last = prefix.last {
                    // An unbroken repeat stays on this prefix, even if the
                    // symbol fell below the shortlist for new extensions.
                    let repeatWeight = exp(Double(logits[base + last]) - Double(peak))
                    next[prefix, default: Score()].nonblank += score.nonblank * repeatWeight
                }
                for (id, weight) in candidates {
                    // Extending by a second copy requires an intervening blank.
                    let source = id == prefix.last ? score.blank : score.total
                    if source * weight > 0 {
                        next[prefix + [id], default: Score()].nonblank += source * weight
                    }
                }
            }

            let ranked = next.sorted {
                if $0.value.total == $1.value.total { return $0.key.lexicographicallyPrecedes($1.key) }
                return $0.value.total > $1.value.total
            }
            guard let scale = ranked.first?.value.total, scale > 0 else { return [] }
            beam.removeAll(keepingCapacity: true)
            for (prefix, score) in ranked.prefix(beamWidth) where score.total > 0 {
                beam.append((prefix, Score(blank: score.blank / scale, nonblank: score.nonblank / scale)))
            }
        }

        guard hasSignal, beam.first?.prefix.isEmpty == false else { return [] }
        var results = [String]()
        for (prefix, _) in beam {
            let line = text(prefix, tokens: tokens)
            if !line.isEmpty && !results.contains(line) { results.append(line) }
            if results.count == 3 { break }
        }
        return results
    }
}

extension CTCSearch {
    /// Log probabilities of alignments that collapse to this exact prefix after
    /// each frame. Probability of *starting* with the prefix also includes paths
    /// with arbitrary suffixes, until EOS requires an exact match.
    private struct Alignment {
        var blank: [Double]
        var total: [Double]
        var prefixScore: Double

        // There is at most one first transition per frame. Its log
        // probability cannot exceed the prior total at that frame because
        // normalized labels are nonpositive and blank is part of total.
        var extensionCeiling: Double {
            let n = total.count - 1
            return (total.dropLast().max() ?? -.infinity) + log(Double(n))
        }
    }

    private struct CTCPrefixScorer {
        let logits: [Float]
        let width: Int
        let normalizers: [Double]
        let initial: Alignment

        init?(logits: [Float], width: Int, relativeToBestFramePath: Bool = false) {
            guard width > 2, !logits.isEmpty, logits.count.isMultiple(of: width) else { return nil }
            var normalizers = [Double]()
            var blanks = [0.0]
            for base in stride(from: 0, to: logits.count, by: width) {
                let row = logits[base..<(base + width)]
                let shift = relativeToBestFramePath ? row.max().map(Double.init) : logPartition(row)
                guard let norm = shift, norm.isFinite else { return nil }
                normalizers.append(norm)
                blanks.append(blanks.last! + Double(row[base]) - norm)
            }
            self.logits = logits
            self.width = width
            self.normalizers = normalizers
            self.initial = Alignment(blank: blanks, total: blanks, prefixScore: 0)
        }

        @inline(__always)
        private func logAdd(_ a: Double, _ b: Double) -> Double {
            if a == -.infinity { return b }
            if b == -.infinity { return a }
            return max(a, b) + log1p(exp(-abs(a - b)))
        }

        // Ranking a prefix needs only the first-entry probabilities.
        // Materialize full forward vectors for the surviving beams below.
        func prefixScore(_ previous: Alignment, by token: Int, prefix: [Int]) -> Double? {
            let length = prefix.count - 1
            guard length < normalizers.count else { return nil }
            let source = prefix.last == token ? previous.blank : previous.total
            var score = -Double.infinity
            for t in length..<normalizers.count {
                let label = Double(logits[t * width + token]) - normalizers[t]
                score = logAdd(score, source[t] + label)
            }
            return score.isFinite ? score : nil
        }

        func extend(_ previous: Alignment, by token: Int, prefix: [Int], score: Double) -> Alignment {
            let length = prefix.count - 1 // exclude SOS
            let source = prefix.last == token ? previous.blank : previous.total
            var blank = [Double](repeating: -.infinity, count: normalizers.count + 1)
            var total = blank
            var nonblank = -Double.infinity
            for t in length..<normalizers.count {
                let base = t * width
                let label = Double(logits[base + token]) - normalizers[t]
                nonblank = logAdd(nonblank, source[t]) + label
                blank[t + 1] = total[t] + Double(logits[base]) - normalizers[t]
                total[t + 1] = logAdd(nonblank, blank[t + 1])
            }
            return Alignment(blank: blank, total: total, prefixScore: score)
        }
    }

    /// Compare a saved sentence with the top hypothesis, using the same frame
    /// emissions as the live reader. Every alignment contains exactly T scores.
    /// Subtracting each frame's maximum cancels the softmax terms and measures
    /// cost relative to the best unconstrained alignment. Only use this shift
    /// for forced labels. Beam pruning requires normalized probabilities.
    static func evidence(logits: [Float], width: Int, saved: [Int], top: [Int]) -> (cost: Double, gap: Double)? {
        guard width > 2, !saved.isEmpty, !top.isEmpty,
              max(saved.count, top.count) <= min(logits.count / width, 96),
              (saved + top).allSatisfy({ $0 > 0 && $0 < width - 1 }),
              logits.allSatisfy(\.isFinite),
              let scorer = CTCPrefixScorer(logits: logits, width: width, relativeToBestFramePath: true)
        else { return nil }
        func cost(_ ids: [Int]) -> Double {
            var state = scorer.initial
            var prefix = [width - 1]
            for token in ids {
                state = scorer.extend(state, by: token, prefix: prefix, score: 0)
                prefix.append(token)
            }
            return -state.total.last!
        }
        let proposed = cost(saved), current = cost(top), n = Double(saved.count)
        guard proposed.isFinite, current.isFinite else { return nil }
        return (proposed / n, (proposed - current) / n)
    }

    private static func logPartition(_ row: ArraySlice<Float>) -> Double? {
        guard let peak = row.max(), peak.isFinite else { return nil }
        let sum = row.reduce(0.0) { $0 + exp(Double($1) - Double(peak)) }
        guard sum.isFinite else { return nil }
        return Double(peak) + log(sum)
    }

    /// Corroboration for the visual rest check. A single plausible piece
    /// anywhere in the hold preserves it. Count blank and EOS in the
    /// denominator but never treat either as evidence of a word.
    static func lacksTokenEvidence(_ logits: [Float], width: Int) -> Bool {
        guard width > 2, !logits.isEmpty, logits.count.isMultiple(of: width) else { return false }
        for offset in stride(from: 0, to: logits.count, by: width) {
            let row = logits[offset..<(offset + width)]
            guard row.allSatisfy(\.isFinite),
                  let piece = row.dropFirst().dropLast().max(),
                  let peak = row.max() else { return false }
            // Compare in shifted probability space to keep the strict
            // boundary unchanged by an arbitrary common logit offset.
            let total = row.reduce(0.0) { $0 + exp(Double($1) - Double(peak)) }
            if 5 * exp(Double(piece) - Double(peak)) >= total { return false }
        }
        return true
    }

    // The exported ranker accepts 96 history positions including SOS.
    // A final path using all T frames for T labels still needs an EOS call.
    private static let historyLimit = 96
    private static let silenceThreshold = log(0.999)

    static func attentionBudget(frames: Int, draft: Bool) -> Int {
        guard frames > 0 else { return 0 }
        if frames >= historyLimit { return historyLimit }
        return draft ? frames : frames + 1
    }

    enum AttentionResult: Equatable {
        case readings([String])
        case silence
        case incomplete
        case unavailable

        /// Only nil permits the caller to try a different decoder. An empty
        /// list is a deliberate decision to withhold text for this hold.
        var accepted: [String]? {
            switch self {
            case .readings(let lines): return lines
            case .silence, .incomplete: return []
            case .unavailable: return nil
            }
        }
    }

    /// Six equal-length histories, with the last vocabulary ID serving as SOS/EOS.
    /// The joint mode follows Auto-AVSR's 0.9 attention + 0.1 CTC beam search.
    static func attentionSearch(
        tokens: [String], maxTokens: Int, ctcLogits: [Float]? = nil,
        bias: VocabularyBias? = nil, ctcWeight: Double = 0.1, tokenReward: Double = 0, draft: Bool = false,
        searchWidth: Int = 6, stopWhenSettled: Bool = true,
        languageWeight: Double = 0, language: (([[Int]]) throws -> [Float])? = nil, predict: ([[Int]]) throws -> [Float]
    ) rethrows -> [String] {
        try attentionResult(tokens: tokens, maxTokens: maxTokens, ctcLogits: ctcLogits, bias: bias,
                            ctcWeight: ctcWeight, tokenReward: tokenReward, draft: draft, searchWidth: searchWidth,
                            stopWhenSettled: stopWhenSettled, languageWeight: languageWeight,
                            language: language, predict: predict).accepted ?? []
    }

    static func attentionResult(
        tokens: [String], maxTokens: Int, ctcLogits: [Float]? = nil,
        bias: VocabularyBias? = nil, ctcWeight: Double = 0.1, tokenReward: Double = 0, draft: Bool = false,
        searchWidth: Int = 6, stopWhenSettled: Bool = true,
        languageWeight: Double = 0, language: (([[Int]]) throws -> [Float])? = nil, predict: ([[Int]]) throws -> [Float]
    ) rethrows -> AttentionResult {
        let width = tokens.count, eos = width - 1, batchSize = searchWidth
        guard (1...40).contains(batchSize), width > 2, maxTokens > 0 else { return .unavailable }
        let scorer = ctcLogits.flatMap { CTCPrefixScorer(logits: $0, width: width) }
        guard ctcLogits == nil || scorer != nil else { return .unavailable }
        if languageWeight != 0 {
            guard (0...1).contains(languageWeight), language != nil,
                  !draft, batchSize <= 6, scorer != nil else { return .unavailable }
        }
        let allowed = (1..<eos).filter { !tokens[$0].isEmpty && !tokens[$0].hasPrefix("<") } + [eos]
        typealias Path = (prefix: [Int], score: Double, alignment: Alignment?, state: Int)
        var live: [Path] = [([eos], 0, scorer?.initial, 0)]
        var finished = [Path]()
        var bestEnd = -Double.infinity
        var weakSteps = 0

        func continuationBound(_ paths: [Path], canAddLabel: Bool = true) -> Double {
            guard let bias else { return paths[0].score + 1e-6 }
            var bound = -Double.infinity
            // A lower-scoring beam can still earn its hint bonus.
            // Leave slack for the Float additions in adjust().
            for path in paths {
                // After all frames are used only EOS remains. It repays
                // unfinished credit and cannot start another hint.
                let bonus = canAddLabel ? bias.remainingBonus(path.state) : -bias.unfinishedCredit(path.state)
                let credit = (1 - ctcWeight) * bonus
                bound = max(bound, path.score + credit + 0.01)
            }
            return bound
        }

        for step in 0..<min(maxTokens, historyLimit) {
            // The compiled ranker always accepts six histories. A wider
            // offline search uses additional groups without expanding padding.
            var logits = [Float]()
            var guidance = [Float]()
            for start in stride(from: 0, to: live.count, by: 6) {
                var batch = live[start..<min(start + 6, live.count)].map(\.prefix)
                let count = batch.count
                while batch.count < 6 { batch.append(batch[0]) }
                let block = try predict(batch)
                guard block.count == width * 6 else { return .unavailable }
                if languageWeight != 0 {
                    guidance = try language?(batch) ?? []
                    guard guidance.count == width * 6, guidance.allSatisfy({ $0.isFinite && $0 <= 0.0001 })
                    else { return .unavailable }
                }
                if live.count <= 6 { logits = block }
                else { logits.append(contentsOf: block.prefix(count * width)) }
            }

            var best: [(row: Int, token: Int, score: Double, prefixScore: Double)] = []
            best.reserveCapacity(batchSize + 1)
            for row in live.indices {
                let base = row * width
                guard let norm = logPartition(logits[base..<(base + width)]) else { continue }
                // Require both visual heads to assign at least 99.9% to the
                // empty sequence before hints or language scores. Every
                // nonempty reading starts with a non-EOS token and requires
                // at least one nonblank frame. Greedy blanks alone say little.
                if step == 0, !draft, let blank = scorer?.initial.total.last,
                   blank >= silenceThreshold, Double(logits[base + eos]) - norm >= silenceThreshold {
                    return .silence
                }
                let repayment = bias?.adjust(&logits, base: base, state: live[row].state) ?? 0
                // ESPnet preselects 1.5 × beam width by attention per row before
                // computing the more expensive alignment scores. Always score EOS.
                let limit = scorer == nil ? batchSize : batchSize * 3 / 2
                var ids = [Int]()
                ids.reserveCapacity(limit + 1)
                var threshold = -Float.infinity
                for id in allowed {
                    let value = logits[base + id]
                    guard value > threshold, value.isFinite else { continue }
                    var position = ids.count
                    while position > 0 && value > logits[base + ids[position - 1]] { position -= 1 }
                    ids.insert(id, at: position)
                    if ids.count > limit { ids.removeLast() }
                    if ids.count == limit { threshold = logits[base + ids[limit - 1]] }
                }
                if scorer != nil && !ids.contains(eos) { ids.append(eos) }

                let path = live[row]
                let ceiling = path.alignment?.extensionCeiling ?? 0
                for id in ids {
                    // Language can penalize a visually supported extension, but
                    // cannot introduce its own token or earn positive credit.
                    // Score after visual preselection, without renormalizing.
                    let prior = guidance.isEmpty ? 0 : languageWeight * min(0, Double(guidance[base + id]))
                    let attention = Double(logits[base + id]) - norm - repayment
                    var prefixScore = 0.0
                    var score = path.score + attention
                    if let scorer, let previous = path.alignment {
                        let ctc: Double
                        if id == eos {
                            ctc = previous.total.last!
                        } else {
                            // No beam slot can be won even at the upper bound.
                            // A small margin keeps floating-point ties in play.
                            if best.count == batchSize, ctcWeight >= 0, ceiling > -1e6 {
                                let upper = path.score + (1 - ctcWeight) * attention + prior
                                    + ctcWeight * (ceiling - previous.prefixScore) + tokenReward
                                if upper + 1e-5 < best[batchSize - 1].score { continue }
                            }
                            guard let value = scorer.prefixScore(previous, by: id, prefix: path.prefix) else { continue }
                            prefixScore = value
                            ctc = value
                        }
                        score = path.score + (1 - ctcWeight) * attention + prior + ctcWeight * (ctc - previous.prefixScore)
                        if id != eos { score += tokenReward }
                    }
                    guard score.isFinite, best.count < batchSize || score > best[batchSize - 1].score else { continue }
                    var position = best.count
                    while position > 0 && score > best[position - 1].score { position -= 1 }
                    best.insert((row, id, score, prefixScore), at: position)
                    if best.count > batchSize { best.removeLast() }
                }
            }

            var next = [Path]()
            var stepEnd = -Double.infinity
            for candidate in best {
                let prefix = live[candidate.row].prefix
                if candidate.token == eos {
                    guard prefix.count > 1 else { continue }
                    stepEnd = max(stepEnd, candidate.score)
                    finished.append((prefix, candidate.score, nil, -1))
                } else {
                    let state = bias?.advance(live[candidate.row].state, by: candidate.token) ?? 0
                    var alignment: Alignment?
                    if let scorer, let previous = live[candidate.row].alignment {
                        alignment = scorer.extend(previous, by: candidate.token, prefix: prefix, score: candidate.prefixScore)
                    }
                    next.append((prefix + [candidate.token], candidate.score, alignment, state))
                }
            }
            // A provisional caption can finish as soon as EOS wins the step.
            // Release still explores alternate completions for the final result.
            if draft && best.first?.token == eos && !finished.isEmpty { break }
            live = next
            if live.isEmpty { break }
            // With unboosted joint scoring a continuation can only lose
            // probability. The CTC paths for a longer prefix are a subset of
            // those for its parent. Account for different tokenizations that
            // render the same text, and leave ties and near ties in play.
            if stopWhenSettled, scorer != nil, tokenReward == 0,
               (0...1).contains(ctcWeight), finished.count >= 3 {
                let bound = continuationBound(live)
                var ahead = Set<String>()
                for path in finished where path.score > bound {
                    let raw = text(path.prefix.dropFirst(), tokens: tokens)
                    let line = bias?.formatted(raw) ?? raw
                    if !line.isEmpty { ahead.insert(line) }
                    if ahead.count == 3 { break }
                }
                if ahead.count == 3 { break }
            }
            // An unlikely ending is compatible with a very strong continuation.
            // Final joint search relies only on the bound above. With it off,
            // the study really does run the same beam to its full budget.
            if draft || scorer == nil {
                bestEnd = max(bestEnd, stepEnd)
                let bound = stepEnd.isFinite ? stepEnd : live[0].score
                weakSteps = bound < bestEnd - 10 ? weakSteps + 1 : 0
                if weakSteps >= 3 { break }
            }
        }

        // No 97th prediction is supported. If an unfinished path can still
        // win, do not insert a weaker early ending or an unterminated prefix.
        if !draft, let scorer, live.first?.prefix.count == historyLimit + 1 {
            let remaining = scorer.normalizers.count - historyLimit
            let bound = continuationBound(live, canAddLabel: remaining > 0) + Double(remaining) * max(0, tokenReward)
            guard finished.contains(where: {
                $0.score > bound && !text($0.prefix.dropFirst(), tokens: tokens).isEmpty
            }) else { return .incomplete }
        }

        if finished.isEmpty, let bias {
            for index in live.indices {
                let debt = bias.unfinishedCredit(live[index].state)
                live[index].score -= debt * (scorer == nil ? 1 : 1 - ctcWeight)
            }
        }
        let paths = finished.isEmpty ? live : finished
        let ranked = paths.sorted {
            if scorer != nil { return $0.score > $1.score }
            return $0.score / Double($0.prefix.count) > $1.score / Double($1.prefix.count)
        }
        var results = [String]()
        for path in ranked {
            let raw = text(path.prefix.dropFirst(), tokens: tokens)
            let line = bias?.formatted(raw) ?? raw
            if !line.isEmpty && !results.contains(line) { results.append(line) }
            if results.count == 3 { break }
        }
        return results.isEmpty ? .unavailable : .readings(results)
    }
}
