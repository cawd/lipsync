r"""Public research helper for verifying an already retrieved correction.

    python -B prime/span_transfer.py --public-data-only --logs data/prime-pilot/memory

The CLI audits the two pinned LipType DEVELOPMENT caches only. They contain
whole-phrase CTC costs, no frame logits. It never imputes missing span scores.
The numerical API below needs only NumPy. No model, training or real user data.

Proposed next check, with the same raw beam, saved library and visual winner:
* Freeze the current decision and the wider protected opportunity screen from
  calibrated_repeat.py before scoring. Keep all existing sensitive-content,
  minimal-pair and alternative-beam guards. An abstention leaves the draft.
* On each candidate, force its pieces on the query and ask how much MORE
  likely each word's deletion is. Also revert just one contiguous edit at
  a time in the otherwise identical sentence. No division by sentence length.
  For an exploratory veto, count any omission or reversion favored by >=10:1.
* Compare the corresponding word regions of the two visual signatures.
  Score only edited positions against a same-recording foil (the best other,
  distinct word). A possible manual suggestion needs positive local margins,
  support over deletion and support over reversion. No automatic expansion.
* Compare unchanged, veto only, and suggestion-only on the same development
  banks. Report exact hits lost, wrong picks stopped, correct/incorrect new
  offers and abstentions by speaker. Keep sparse repeats, unsaved, removal,
  other-topic and nearest-wrong stress separate. Include a shuffled-positions
  control. Block promotion on any extra wrong offer or lost automatic hit.
  New recordings of partial phrases, changed names, negations, quantities and
  unseen speakers are essential before drawing any deployment conclusion.

For a future public benchmark, collect the exact word-piece grouping used by
the reader, the candidate and draft token IDs, and just the blank and used
emission columns, before CTC pruning. Select columns from the full frame
logits, never substitute floors for unavailable labels. The optional visual
comparison uses the two existing 24-bin signatures plus a saved-clip CTC
alignment computed once on enrollment. It needs no second query model pass.

    proposed = word_groups(saved_ids, vocabulary)
    draft = word_groups(beam_ids, vocabulary)
    query = CTCSpans(query_matrix, saved_ids, columns=query_column_ids)
    enrolled = CTCSpans(saved_matrix, saved_ids, columns=saved_column_ids)
    visual = local_margins(query, enrolled, proposed, query_signature, saved_signature)
    measurements = inspect_candidate(query, draft, proposed, visual=visual)

Both visual alignments condition on the same forced labels. Apparent
agreement can be induced by that conditioning. Keep the shuffled comparison
and do not treat this evidence as statistically independent of CTC.
"""
import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
from difflib import SequenceMatcher
import json
import math
from numbers import Integral
from pathlib import Path

import numpy as np


def require(ok, message):
    if not ok:
        raise ValueError(message)


def _integer(x):
    return isinstance(x, Integral) and not isinstance(x, bool)


def word_groups(ids, vocabulary):
    """Respect the decoder's actual tokenization, including standalone ▁."""
    words = []
    for i in ids:
        require(_integer(i) and 1 < i < len(vocabulary)-1, "Special or unknown token")
        piece = vocabulary[i]
        require(piece and not piece.startswith("<") and "▁" not in piece[1:], "Invalid word boundary")
        if piece.startswith("▁"):
            words.append([])
        require(words, "Missing word boundary")
        words[-1].append(int(i))
    require(words and all("".join(vocabulary[i] for i in word)[1:].strip() for word in words),
            "Empty word")
    return tuple(tuple(word) for word in words)


@dataclass(frozen=True)
class _State:
    """Log mass after t frames ending in blank or the last emitted label."""
    blank: np.ndarray
    emit: np.ndarray
    total: np.ndarray


def _stay_or_enter(source, emission):
    """y[t+1] = emission[t] + logaddexp(y[t], source[t]), y[0] = -inf."""
    cumulative = np.r_[0., np.cumsum(emission)]
    entries = np.logaddexp.accumulate(source[:-1] - cumulative[:-1])
    return np.r_[-np.inf, cumulative[1:] + entries]


def _extend(state, previous, label, columns):
    source = state.blank if previous == label else state.total
    emit = _stay_or_enter(source, columns[label])
    blank = _stay_or_enter(emit, columns[0])
    return _State(blank, emit, np.logaddexp(blank, emit))


def _table(labels, columns):
    blank = np.r_[0., np.cumsum(columns[0])]
    states = [_State(blank, np.full_like(blank, -np.inf), blank)]
    for i, label in enumerate(labels):
        states.append(_extend(states[-1], labels[i-1] if i else None, label, columns))
    return states


def _join(left, last, right, first):
    """One unique cut per path, just before the suffix's first emission.

    Ending the prefix with an intervening blank is mandatory when deleting
    or replacing a span makes identical pieces adjacent. Splitting at any
    blank instead would count a path once per possible split.
    """
    source = left.blank if last == first else left.total
    return source[:-1] + right.emit[:0:-1]


class CTCSpans:
    """Exact edit likelihood ratios and frame posteriors from one held utterance.

    columns maps matrix columns to *original* token IDs. All alternatives use
    the same per-frame shift. It cancels in ratios even for compact matrices.
    """

    def __init__(self, logits, labels, *, columns=None, eos=5048):
        x = np.asarray(logits)
        require(x.ndim == 2 and 1 <= len(x) <= 375 and x.dtype.kind == "f"
                and _integer(eos) and eos > 2, "Expected frame-major CTC emissions")
        ids = tuple(range(x.shape[1])) if columns is None else tuple(columns)
        require((columns is not None or x.shape[1] == eos+1) and len(ids) == x.shape[1]
                and all(_integer(i) and 0 <= i <= eos for i in ids)
                and 0 in ids and len(set(ids)) == len(ids), "Missing or ambiguous CTC columns")
        x = x.astype(np.float64)
        require(np.isfinite(x).all(), "Nonfinite CTC emissions")
        x -= x.max(1, keepdims=True)
        require(np.isfinite(x).all(), "Invalid CTC dynamic range")
        self.columns = {i: x[:,j] for j,i in enumerate(ids)}
        self.eos, self.frames = eos, len(x)
        self.labels = tuple(labels)
        self._check(self.labels)
        require(self.labels, "Empty forced sequence")
        self.forward = _table(self.labels, self.columns)
        self.backward = _table(self.labels[::-1], {i:v[::-1] for i,v in self.columns.items()})
        self.total = float(self.forward[-1].total[-1])
        require(math.isfinite(self.total) and math.isclose(self.total, self.backward[-1].total[-1],
                rel_tol=1e-10, abs_tol=1e-7), "Invalid forced alignment")

    def _check(self, ids):
        require(len(ids) <= 96 and all(_integer(i) and 1 < i < self.eos and i in self.columns for i in ids),
                "Unknown, invalid or missing piece")
        require(len(ids) + sum(a == b for a,b in zip(ids, ids[1:])) <= self.frames,
                "Infeasible CTC sequence")

    def _range(self, start, end):
        require(_integer(start) and _integer(end) and 0 <= start <= end <= len(self.labels),
                "Invalid half-open span")

    def margin(self, start, end, replacement=()):
        """log P(forced) - log P(edited). Positive favors keeping the span."""
        self._range(start, end)
        replacement = tuple(replacement)
        self._check(self.labels[:start] + replacement + self.labels[end:])
        left = self.forward[start]
        previous = self.labels[start-1] if start else None
        for label in replacement:
            left = _extend(left, previous, label, self.columns)
            previous = label
        if end == len(self.labels):
            edited = left.total[-1]
        else:
            right = self.backward[len(self.labels)-end]
            edited = np.logaddexp.reduce(_join(left, previous, right, self.labels[end]))
        require(math.isfinite(edited), "Unscorable counterfactual")
        return float(self.total - edited)

    def occupancy(self, start, end):
        """Probability that t falls between the first and last span emissions.

        Includes internal blanks. Uses exact entry and exit marginals, no
        maximum-path timestamps and no hand-selected temporal padding.
        """
        self._range(start, end)
        require(start < end, "Empty visual span")
        y, n = self.labels, len(self.labels)
        enter = _join(self.forward[start], y[start-1] if start else None,
                      self.backward[n-start], y[start])
        leave = _join(self.backward[n-end], y[end] if end < n else None,
                      self.forward[end], y[end-1])[::-1]
        p, q = np.exp(enter-self.total), np.exp(leave-self.total)
        require(abs(p.sum()-1) < 1e-6 and abs(q.sum()-1) < 1e-6, "Invalid CTC boundary masses")
        # P(start <= t <= last) = P(start <= t) - P(last < t).
        coverage = np.cumsum(p) - np.r_[0., np.cumsum(q[:-1])]
        require(coverage.min() >= -1e-6 and coverage.sum() > .99, "Invalid CTC occupancy")
        return coverage.clip(0, 1)


def _flat(words):
    return tuple(x for word in words for x in word)


def _boundaries(words):
    require(1 <= len(words) <= 96 and all(words), "Missing word pieces")
    return np.cumsum([0, *(len(w) for w in words)]).tolist()


def _vectors(alignment, signature, boundaries):
    """Move word-posteriors to the 24 equal-duration bins used by VisualSignature."""
    matrix = np.asarray(signature, dtype=np.float64)
    require(matrix.ndim == 2 and matrix.shape[0] == 24 and np.isfinite(matrix).all()
            and np.allclose(np.linalg.norm(matrix, axis=1), 1, atol=1e-4), "Invalid normalized signature")
    n = alignment.frames
    t = np.arange(n)[:,None] * 24
    b = np.arange(24)[None,:] * n
    overlap = (np.minimum(t+24, b+n) - np.maximum(t,b)).clip(min=0) / 24
    occupancy = np.stack([alignment.occupancy(i,j) for i,j in zip(boundaries, boundaries[1:])])
    vectors = (occupancy @ overlap) @ matrix
    norms = np.linalg.norm(vectors, axis=1, keepdims=True)
    require((norms > 1e-8).all(), "No visual evidence for a span")
    return vectors / norms


def local_margins(query, enrollment, saved_words, query_signature, saved_signature):
    """Contrast the same saved position with other words in this recording."""
    require(query.labels == enrollment.labels == _flat(saved_words), "Mismatched saved alignment")
    bounds = _boundaries(saved_words)
    q = _vectors(query, query_signature, bounds)
    s = _vectors(enrollment, saved_signature, bounds)
    require(q.shape == s.shape and len(set(saved_words)) > 1, "Missing distinct visual foil")
    matrix = q @ s.T
    return [float(matrix[i,i] - max(matrix[i,j] for j,w in enumerate(saved_words) if w != word))
            for i,word in enumerate(saved_words)]


def inspect_candidate(query, draft_words, saved_words, *, visual=None):
    """Audit only. No raw words, frame vectors or corrected text are returned.

    Each word is a tuple of original subword IDs. query is the CTCSpans
    instance forcing the saved phrase on the new hold. Use local_margins
    for the optional visual argument. An unsupported foil raises rather than
    assigning infinite evidence to the saved candidate.
    """
    require(query.labels == _flat(saved_words), "Mismatched proposed phrase")
    query._check(_flat(draft_words))
    bounds = _boundaries(saved_words)
    _boundaries(draft_words)
    if visual is not None:
        require(len(visual) == len(saved_words) and all(math.isfinite(v) and abs(v) <= 2.0001 for v in visual),
                "Invalid visual margins")
    blocks = SequenceMatcher(None, saved_words, draft_words, autojunk=False).get_opcodes()
    reversions, drops, changed = [], [], []
    removed_draft = 0
    for kind,i,j,a,b in blocks:
        if kind == "equal":
            continue
        reversions.append(query.margin(bounds[i], bounds[j], _flat(draft_words[a:b])))
        # A shorter replacement can silently remove a qualifier even if
        # the matcher groups it with a neighboring substitution.
        removed_draft += max(0, (b-a) - (j-i))
        for k in range(i,j):
            changed.append(k)
            drops.append(query.margin(bounds[k],bounds[k+1]))
    require(reversions, "No proposed edit")
    local = min(visual[k] for k in changed) if visual is not None and changed else None
    return dict(blocks=len(reversions), changed_saved_words=len(changed),
                draft_only_words=removed_draft, weakest_reversion=min(reversions),
                weakest_word=min(drops) if drops else None, weakest_visual=local,
                tenfold_word_veto=bool(drops and min(drops) <= -math.log(10)),
                tenfold_reversion_veto=min(reversions) <= -math.log(10),
                tenfold_veto=min(reversions+drops) <= -math.log(10),
                corroborated=bool(local is not None and local > 0 and not removed_draft
                                  and min(reversions+drops) > 0))


def coverage(logs):
    """Development coverage only. Cached CTC costs can compare whole strings.

    Count a measured deletion only if its exact normalized form is already
    the top transcript or a saved phrase in the *available* library. Do not
    use the suppressed target for any foil in the negative controls.
    """
    if __package__:
        from . import calibrated_repeat as study
    else:
        import calibrated_repeat as study
    output = {}
    for name, table in study.development_logs(logs).items():
        counts = defaultdict(Counter)
        for batch in table.values():
            samples, phrases = batch["samples"], batch["phrases"]
            target = {k.rsplit("_",1)[0]: i for i,k in enumerate(samples)}
            partial = study.sparse(samples)
            for q in batch["queries"]:
                expected = target[q["id"].rsplit("_",1)[0]]
                entries = study.gate.evidence(batch,q)
                paths = q["paths"]
                draft = study.gate.words(paths[0])
                for panel, selected in study.panels(samples,q["id"],entries,expected,partial):
                    order = study.rank(entries, selected)
                    if not order:
                        counts[panel]["no_candidate"] += 1
                        continue
                    winner = order[0]
                    current, broader = study.decisions(entries, paths, order)
                    proposed = study.gate.words(phrases[winner])
                    blocks = SequenceMatcher(None, draft, proposed, autojunk=False).get_opcodes()
                    edits = [b for b in blocks if b[0] != "equal"]
                    changed = [i for _,_,_,a,b in edits for i in range(a,b)]
                    available = {tuple(study.gate.words(phrases[i])) for i in selected}
                    available.add(tuple(draft))
                    covered = [tuple(proposed[:k]+proposed[k+1:]) in available for k in changed]
                    flags = dict(queries=1, different=bool(edits), nearest_correct=winner == expected,
                                 nested=len(edits)==1 and blocks[0][0]==blocks[-1][0]=="equal",
                                 no_shared_word=not set(draft).intersection(proposed),
                                 multiple_blocks=len(edits)>1, changed_words=len(changed),
                                 deletion_text_found=sum(covered), all_deletions_found=bool(covered) and all(covered),
                                 whole_candidate_preferred=q["ctc"][winner+1] < q["ctc"][0])
                    groups = [panel]
                    if panel == "repeats" and winner == expected and current is None:
                        groups.append("missed_nearest")
                    if current is not None:
                        groups.append(panel+"_current")
                    if broader is not None and current is None:
                        groups.append(panel+"_additional")
                    for key in groups:
                        counts[key].update({k:int(v) for k,v in flags.items()})
        output[name] = dict(counts)
    return dict(split="dev", native=False, measured_span_logits=False, **output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", required=True, action="store_true")
    parser.add_argument("--logs", required=True, type=Path)
    print(json.dumps(coverage(parser.parse_args().logs), indent=2, allow_nan=False))
