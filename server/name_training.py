"""Mac-only name examples derived in memory from corrected introductions."""

import hashlib
import json
import re
import unicodedata

import numpy as np
import torch

from samples import FRAME_BYTES, atomic_writer
from train import _phrase_key

MAX_ALIGNMENTS = 8
MAX_EXAMPLES = 6

_INTRO = re.compile(r"\bmy\s+name\s+is\s+([a-z]+(?:['-][a-z]+)*(?:\s+[a-z]+(?:['-][a-z]+)*){0,2})[.!?]?$",
                    re.IGNORECASE | re.ASCII)
_NON_NAMES = {"a", "an", "and", "but", "or", "the", "my", "is", "am", "are", "was", "will", "to", "not",
              "really", "actually", "just", "here", "there", "i", "i'm", "this", "that", "it", "you"}


def introduction(phrase):
    text = unicodedata.normalize("NFKC", phrase).strip().replace("’", "'")
    match = _INTRO.search(text)
    if not match or set(match[1].lower().split()) & _NON_NAMES:
        return None
    return text[:match.start(1)].strip(), match[1]


def align(log_probs, tokens):
    """Viterbi alignment of nonblank labels in a CTC graph, returning half-open spans."""
    frames = len(log_probs)
    if not tokens or frames < len(tokens) or not np.isfinite(log_probs).all():
        return None
    expanded = np.zeros(2 * len(tokens) + 1, dtype=np.int32)
    expanded[1::2] = tokens
    # A two-state jump may skip only a blank between *different* tokens.
    jump = np.zeros(len(expanded), dtype=bool)
    jump[2:] = (expanded[2:] != 0) & (expanded[2:] != expanded[:-2])
    back = np.zeros((frames, len(expanded)), dtype=np.int8)
    scores = np.full((3, len(expanded)), -np.inf)
    scores[0, 0] = 0
    for t in range(frames):
        scores[1, 1:] = scores[0, :-1]
        scores[2, 2:] = scores[0, :-2]
        scores[2, ~jump] = -np.inf
        back[t] = scores.argmax(axis=0)
        scores[0] = scores.max(axis=0) + log_probs[t, expanded]
    end = scores[0, -2:]
    if not np.isfinite(end.max()):
        return None
    state = len(expanded) - 2 + int(end.argmax())
    spans = [[frames, 0] for _ in tokens]
    for t in reversed(range(frames)):
        if state % 2:
            span = spans[state // 2]
            span[0] = t
            span[1] = max(span[1], t + 1)
        state -= int(back[t, state])
    return spans


@torch.no_grad()
def name_span(model, phrase, features):
    """Return (name, start frame, exclusive end frame) or None if alignment is unreliable."""
    parsed = introduction(phrase)
    if parsed is None:
        return None
    prefix, name = parsed
    full = model.labels(phrase).tolist()
    before = model.labels(prefix).tolist()
    suffix = model.labels(name).tolist()
    if not before or not suffix or full != before + suffix or len(full) > 96:
        return None
    if any(not 0 < i < len(model.tokens) - 1 or model.tokens[i].startswith("<") for i in full):
        return None
    # Always locate the boundary using the frozen, unadapted encoder. An adapter
    # trained on a previous guess must not reinforce its own alignment errors.
    logp = model.video.ctc.log_softmax(model.encode(features))[0].cpu().numpy()
    spans = align(logp, full)
    if spans is None:
        return None
    first = len(before)
    # CTC is spiky. Check peak support per token rather than requiring each
    # frame in a name to have higher probability than the blank.
    peaks = np.array([logp[a:b, token].max() for token, (a, b) in zip(full, spans)])
    anchor, evidence = peaks[max(first - 3, 0):first], peaks[first:]
    if anchor.mean() < -3.5 or anchor[-1] < -5:
        return None
    if evidence.mean() < -7.5 or evidence.min() < -14 or evidence.max() < -4:
        return None
    # At 25 fps keep up to 200 ms before the first name token and 240 ms
    # after its last emission. Never include a preceding label's emission.
    start = max(spans[first - 1][1], spans[first][0] - 5)
    end = min(len(logp), spans[-1][1] + 6)
    minimum = len(suffix) + sum(a == b for a, b in zip(suffix, suffix[1:]))
    if start < 5 or end - start < max(8, 4 * len(name.split()), minimum) or end - start > 125:
        return None
    return name, start, end


def examples(model, corrections, calibration, destination):
    """Augment trusted full corrections using only in-memory frontend slices."""
    reserved = {_phrase_key(phrase) for phrase, _ in calibration}
    reserved_video = {clip for _, clip in calibration}
    windows = {}
    training = []
    attempts = 0
    for phrase, clip, features in corrections:  # newest first
        if attempts >= MAX_ALIGNMENTS or len(training) >= MAX_EXAMPLES:
            break
        parsed = introduction(phrase)
        if parsed is None or clip in reserved_video or _phrase_key(parsed[1]) in reserved:
            continue
        key = _phrase_key(phrase)
        if any(label and label in key for label in reserved):
            continue
        attempts += 1
        window = name_span(model, phrase, features)
        if window is None:
            continue
        name, start, end = window
        if clip[start * FRAME_BYTES:end * FRAME_BYTES] in reserved_video:
            continue
        digest = hashlib.sha256(clip)
        digest.update(phrase.encode("utf-8"))
        identity = digest.hexdigest()
        if identity in windows:
            continue
        windows[identity] = [start, end]
        training.append((model.labels(name), features[:, start:end, :]))
    # Replace the entire index on every run so relabeled or aged-out examples
    # cannot keep matching. It contains neither the user's words nor pixels.
    with atomic_writer(destination) as output:
        output.write(json.dumps(windows, separators=(",", ":")).encode())
    return training
