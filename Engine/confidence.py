"""Confidence in a final reading, from evidence the reader already has.

The value estimates the share of words that are right. Four signals feed a
fixed logistic function: how well the beams agree with the winner, the
winner's lead over the runner-up, and its FLARE and Qwen scores. The weights
and threshold were fitted on 244 mouth-only clips; see README.md.
"""
import math
import re
import unicodedata

import numpy as np

NAMES = ("agreement", "margin", "flare", "language")
# Clip ranges keep one extreme input from dominating.
RANGES = dict(agreement=(0.0, 1.0), margin=(0.0, 0.4), flare=(-1.0, 0.0), language=(-7.0, -2.0))
NEUTRAL_LANGUAGE = -4.7
TEMPERATURE = 0.25
WEIGHTS = dict(agreement=1.26, margin=1.76, flare=5.24, language=0.40)
INTERCEPT = 2.74
LOW = 0.45


def _words(text):
    return re.findall(r"\w+", unicodedata.normalize("NFKC", text).casefold())


def _edits(a, b):
    row = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        previous, row[0] = row[0], i
        for j, y in enumerate(b, 1):
            previous, row[j] = row[j], min(row[j] + 1, row[j-1] + 1, previous + (x != y))
    return row[-1]


def similarity(a, b):
    """1 for identical word lists, 0 when every word differs."""
    longest = max(len(a), len(b))
    return 1 - _edits(a, b) / longest if longest else 1.0


def _total(row):
    _, flare, language, bias = row
    return flare + bias + (0.0 if language is None else 0.25 * language)


def _agreement(target, beam):
    """Score-weighted word overlap between the winner and one beam."""
    rows = [(_words(t), s) for t, s in beam if "<unk>" not in t and math.isfinite(s) and _words(t)]
    if not rows:
        return 0.0
    top = max(s for _, s in rows)
    weights = [math.exp((s - top) / TEMPERATURE) for _, s in rows]
    return sum(w * similarity(target, words) for w, (words, _) in zip(weights, rows)) / sum(weights)


def signals(text, first, second, rows):
    """Summarize both beams and the `Reranker.rank` rows for the winning text."""
    winner = next(row for row in rows if row[0] == text)
    target = _words(text)
    beams = [beam for beam in (first, second) if beam]
    agreement = sum(_agreement(target, beam) for beam in beams) / len(beams) if beams else 0.0
    others = [_total(row) for row in rows if row[0] != text]
    margin = _total(winner) - max(others) if others else RANGES["margin"][1]
    # Learned support stands in for visual evidence the decoder underweights.
    raw = dict(agreement=agreement, margin=margin, flare=winner[1] + winner[3],
               language=NEUTRAL_LANGUAGE if winner[2] is None else winner[2])
    return {name: min(RANGES[name][1], max(RANGES[name][0], raw[name])) for name in NAMES}


def estimate(values):
    z = INTERCEPT + sum(WEIGHTS[name] * values[name] for name in NAMES)
    return 1 / (1 + math.exp(-max(-30.0, min(30.0, z))))


def is_low(value):
    return bool(value < LOW)


def auroc(scores, labels):
    """Chance that a random positive outranks a random negative."""
    scores, labels = np.asarray(scores, float), np.asarray(labels, bool)
    pos, neg = scores[labels], scores[~labels]
    if not len(pos) or not len(neg):
        return None
    return float(((pos[:, None] > neg).mean() + .5 * (pos[:, None] == neg).mean()))


def report(samples, threshold=None):
    """Aggregate behavior of the threshold on (confidence, reference, text) samples."""
    threshold = LOW if threshold is None else threshold
    if not samples:
        return dict(readings=0, threshold=threshold)
    scores = np.array([s for s, _, _ in samples], float)
    lengths = np.array([max(1, len(_words(r))) for _, r, _ in samples])
    edits = np.array([_edits(_words(r), _words(t)) for _, r, t in samples])
    low, wrong = scores < threshold, edits > 0

    def group(mask):
        n = int(mask.sum())
        return dict(readings=n, exact=int((~wrong & mask).sum()),
                    wer_pct=round(100 * float(edits[mask].sum() / lengths[mask].sum()), 2) if n else None)

    area = auroc(scores, ~wrong)
    return dict(readings=len(samples), threshold=threshold,
                low_pct=round(100 * float(low.mean()), 2),
                auroc_exact=None if area is None else round(area, 3),
                low=group(low), other=group(~low))
