"""Local memory of span-level corrections, gated by visual similarity.

Each correction the user makes is split into the short spans that were wrong.
A span keeps a compact summary of the visual features around it and the word
on either side, so it can help again inside a different sentence.
"""
from __future__ import annotations

import base64
import binascii
import copy
from dataclasses import dataclass, field
from difflib import SequenceMatcher
from functools import lru_cache
import hashlib
import json
import math
import os
from pathlib import Path
import re
import secrets
import tempfile
import unicodedata

import numpy as np

VERSION = 1
WIDTH = 768            # FLARE feature width
DIM = 128              # stored width after a fixed random projection
STEPS = 4              # pooled time steps kept per span
MIN_SPAN, MAX_SPAN_FRAMES = 10, 80
MAX_FRAMES = 2000

MAX_ENTRIES = 300
MAX_EXAMPLES, MAX_REJECTS = 4, 3
MAX_WORDS = 3          # longest stored span
MAX_WORD = 32
MAX_TEXT_WORDS = 200
MAX_PER_RECORD = 12
MAX_CONTEXT = 12       # words kept on each side for display
MAX_FILE = 16_000_000
MAX_PROPOSALS = 3

# Visual gate, in mean cosine similarity of the pooled steps. On single-speaker
# silent clips unrelated words score about 0.13 (90th percentile near 0.27),
# the same word in another sentence about 0.25, and in a repeated one about 0.7.
GATE = 0.30
RAMP = 0.20
CONTEXT_RELIEF = 0.08
COMMON_EXTRA = 0.12
GAP_EXTRA = 0.10       # insertions and deletions
UNLIKE_EXTRA = 0.10    # substitutions between unrelated spellings
SUPPORT_RELIEF = 0.05  # per extra confirmation
LOOSE_EXTRA = 0.15     # spans cut from long garbled runs
BOUNDARY_EXTRA = 0.08  # both spans touch the same end of a sentence
TRANSFER_GATE = 0.50   # same look, different misreading
INSET = 4
SEARCH = 10            # frames searched either side of the expected position
DRIFT = 0.01           # cost per frame away from the expected position
SCALES = (0.8, 1.0, 1.25)
TEXT_ONLY = 0.5        # strength when no visual evidence exists

# FLARE mean token log probability. Beam candidates usually lie within 0.3 of
# the best, but a corrected span outside the beam costs about 0.3 to 0.5 under
# forced scoring plus reranking, less in longer phrases. A single strong match
# is worth 0.8 of WORD_BIAS divided by the number of words.
WORD_BIAS = 8.0
SPAN_BIAS = (0.45, 1.5)
MAX_BIAS = 2.5
MAX_WEIGHT = 5.0

COMMON = frozenset("""a an the and or but so to of in on at by for from with as is am are was
were be been it its it's i i'm me my we us our you your he him his she her they them their
this that these those there here do does did have has had not no yes if then than just
can will would could should what""".split())


def _projection():
    # Built from a hash so stored keys never depend on a numpy generator.
    raw = hashlib.shake_256(b"lipsync-corrections-v1").digest(WIDTH * DIM)
    signs = np.frombuffer(raw, np.uint8).astype(np.float32) - 127.5
    return (signs.reshape(WIDTH, DIM) / (74.0 * math.sqrt(DIM))).astype(np.float32)


_PROJECT = None


def _unit(x):
    return x / np.maximum(np.linalg.norm(x, axis=-1, keepdims=True), 1e-8)


# ---------------------------------------------------------------- text

def words(text) -> tuple[str, ...]:
    """Lowercase words in the alphabet FLARE can spell."""
    if not isinstance(text, str):
        return ()
    text = text[:8192].replace("’", "'").replace("‘", "'")
    text = unicodedata.normalize("NFKD", text)
    text = "".join(c for c in text if not unicodedata.combining(c)).casefold()
    found = (w.strip("'") for w in re.findall(r"[a-z0-9']+", text))
    return tuple(w for w in found if w)[:MAX_TEXT_WORDS]


@lru_cache(maxsize=8192)
def _likeness(a: str, b: str) -> float:
    return SequenceMatcher(None, a, b, autojunk=False).ratio()


def _common(span) -> bool:
    return bool(span) and all(w in COMMON or len(w) <= 2 for w in span)


def _align(a, b):
    """Edit path as (i0, i1, j0, j1, same). Similar spellings are cheaper to substitute."""
    n, m = len(a), len(b)
    cost = [[0.0] * (m + 1) for _ in range(n + 1)]
    move = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(1, n + 1):
        cost[i][0], move[i][0] = float(i), 1
    for j in range(1, m + 1):
        cost[0][j], move[0][j] = float(j), 2
    for i in range(1, n + 1):
        x, up, row = a[i - 1], cost[i - 1], cost[i]
        for j in range(1, m + 1):
            y = b[j - 1]
            best, step = up[j - 1] + (0.0 if x == y else 1.0 - 0.4 * _likeness(x, y)), 0
            if up[j] + 1 < best:
                best, step = up[j] + 1, 1
            if row[j - 1] + 1 < best:
                best, step = row[j - 1] + 1, 2
            row[j], move[i][j] = best, step
    path, i, j = [], n, m
    while i or j:
        step = move[i][j]
        di, dj = (1, 1) if step == 0 else (1, 0) if step == 1 else (0, 1)
        path.append((i - di, i, j - dj, j, step == 0 and a[i - 1] == b[j - 1]))
        i, j = i - di, j - dj
    return path[::-1]


def _size(run):
    return run[-1][1] - run[0][0], run[-1][3] - run[0][2]


def _split(run):
    """Cut a long run of edits into short spans along the alignment."""
    size = max(_size(run))
    if size <= MAX_WORDS:
        return [run]
    target = size / math.ceil(size / 2)
    chunks, current = [], []
    for step in run:
        if current and (max(_size(current)) >= target or max(_size(current + [step])) > MAX_WORDS):
            chunks.append(current)
            current = []
        current.append(step)
    chunks.append(current)
    # A one-sided leftover joins a neighbor when there is room.
    merged = []
    for chunk in chunks:
        if merged and (0 in _size(chunk) or 0 in _size(merged[-1])) \
                and max(_size(merged[-1] + chunk)) <= MAX_WORDS:
            merged[-1] = merged[-1] + chunk
        else:
            merged.append(chunk)
    return merged


def edits(heard, corrected):
    """Return wrong spans (i0, i1, j0, j1) and the index pairs left unchanged."""
    spans, kept = _edits(heard, corrected)
    return [s[:4] for s in spans], kept


def _edits(heard, corrected):
    """As `edits`, with a flag on each span that was cut from a longer run."""
    spans, kept, run = [], [], []

    def flush():
        if run:
            chunks = _split(run)
            for chunk in chunks:
                spans.append((chunk[0][0], chunk[-1][1], chunk[0][2], chunk[-1][3], len(chunks) > 1))
            run.clear()

    for step in _align(heard, corrected):
        if step[4]:
            flush()
            kept.append((step[0], step[2]))
        else:
            run.append(step)
    flush()
    return spans, kept


def _find(text, span):
    n = len(span)
    if not n:
        return []
    return [i for i in range(len(text) - n + 1) if text[i] == span[0] and text[i:i + n] == span]


def _sides(text, start, end):
    return (text[start - 1] if start > 0 else "", text[end] if end < len(text) else "")


# ---------------------------------------------------------------- vision

class _Clip:
    """Projected features of one reading with the active region located."""

    def __init__(self, features):
        global _PROJECT
        if _PROJECT is None:
            _PROJECT = _projection()
        x = features @ _PROJECT
        self.n = len(x)
        self.start, self.stop = self._active(features)
        # FLARE marks both ends of an utterance alike, whatever was said.
        inset = INSET if self.stop - self.start >= 40 else 0
        self.low, self.high = self.start + inset, self.stop - inset
        self.sums = np.concatenate([np.zeros((1, DIM), np.float32), np.cumsum(_unit(x), 0)])
        self.cache, self.banks = {}, {}

    @staticmethod
    def _active(features):
        """Trim quiet lead-in and tail, where FLARE features vary least."""
        n = len(features)
        if n < 30:
            return 0, n
        energy = np.linalg.norm(features - features.mean(0), axis=1)
        energy = np.convolve(np.pad(energy, 3, mode="edge"), np.ones(7) / 7, "valid")
        idx = np.flatnonzero(energy > 0.85 * np.percentile(energy, 80))
        if not len(idx):
            return 0, n
        limit = int(0.35 * n)
        start, stop = min(int(idx[0]), limit), max(int(idx[-1]) + 1, n - limit)
        return (start, stop) if stop - start >= 0.4 * n else (0, n)

    def bounds(self, text):
        weight = np.array([len(w) + 2.0 for w in text])
        edge = np.concatenate([[0.0], np.cumsum(weight)]) / max(weight.sum(), 1e-9)
        return self.start + edge * (self.stop - self.start)

    def where(self, text, start, end):
        """Center and length in frames of text[start:end]."""
        edge = self.bounds(text)
        a, b = edge[start], edge[end]
        return (a + b) / 2, int(np.clip(round(b - a), min(MIN_SPAN, self.n), min(MAX_SPAN_FRAMES, self.n)))

    def bank(self, length):
        """Every window of this length, one per starting frame."""
        if length not in self.banks:
            self.banks[length] = self.pool(np.arange(self.n - length + 1), length)
        return self.banks[length]

    def pool(self, starts, length):
        starts = np.asarray(starts)
        cut = np.round(np.linspace(0, length, STEPS + 1)).astype(int)
        out = np.stack([self.sums[starts + q] - self.sums[starts + p] for p, q in zip(cut[:-1], cut[1:])], 1)
        return _unit(out)

    def _range(self, length):
        return (self.low, self.high - length) if self.high - self.low >= length else (0, self.n - length)

    def key(self, center, length):
        start = int(np.clip(round(center - length / 2), *self._range(length)))
        return _quantize(self.pool([start], length)[0])

    def match(self, example, center):
        """Best similarity of a stored example near `center`."""
        slot = (id(example), round(center))
        hit = self.cache.get(slot)
        if hit is not None:
            return hit
        best = -1.0
        for scale in SCALES:
            length = int(np.clip(round(example.frames * scale), min(STEPS, self.n), self.n))
            mid = round(center - length / 2)
            first, last = self._range(length)
            lo = int(np.clip(mid - SEARCH, first, last))
            hi = int(np.clip(mid + SEARCH, first, last))
            starts = np.arange(lo, hi + 1, 2)
            sim = np.einsum("nkd,kd->n", self.bank(length)[starts], example.key) / STEPS
            best = max(best, float((sim - DRIFT * np.abs(starts - np.clip(mid, first, last))).max()))
        self.cache[slot] = best
        return best


def _clip(features):
    if features is None:
        return None
    try:
        x = np.asarray(features, dtype=np.float32)
    except (TypeError, ValueError):
        return None
    if x.ndim != 2 or x.shape[1] != WIDTH or not STEPS <= len(x) <= MAX_FRAMES:
        return None
    if not np.isfinite(x).all():
        return None
    peak = float(np.abs(x).max())
    if peak < 1e-6:
        return None
    if peak > 1e3 or peak < 1e-2:
        x = x / peak
    return _Clip(x)


def _quantize(key):
    scale = max(float(np.abs(key).max()), 1e-8)
    return _unit(np.round(key / scale * 127).astype(np.float32))


def _pack(key):
    scale = max(float(np.abs(key).max()), 1e-8)
    return base64.b64encode(np.round(key / scale * 127).astype(np.int8).tobytes()).decode()


def _unpack(text):
    if not isinstance(text, str) or len(text) > 2 * STEPS * DIM:
        raise ValueError
    raw = base64.b64decode(text, validate=True)
    if len(raw) != STEPS * DIM:
        raise ValueError
    key = np.frombuffer(raw, np.int8).astype(np.float32).reshape(STEPS, DIM)
    if not key.any(1).all():
        raise ValueError
    return _unit(key)


def _context(text, start, end, hidden=(0, 0)):
    """The words around text[start:end], bounded for storage and display.

    `hidden` counts words at each end that the user never saw.
    """
    def side(run, unseen):
        seen = run[:max(0, len(run) - unseen)]
        kept = []
        for w in seen[:MAX_CONTEXT]:
            if len(w) > MAX_WORD:
                break
            kept.append(w)
        return tuple(kept), len(kept) < len(run)
    before, cut_before = side(text[:start][::-1], hidden[0])
    after, cut_after = side(text[end:], hidden[1])
    return before[::-1], after, cut_before, cut_after


# ---------------------------------------------------------------- memory

@dataclass(eq=False)
class _Example:
    left: str
    right: str
    frames: int = 0
    key: np.ndarray | None = None
    loose: bool = False    # cut from a long garbled run, so its alignment is doubtful

    def dump(self):
        row = dict(left=self.left, right=self.right)
        if self.loose:
            row["loose"] = True
        if self.key is not None:
            row.update(frames=self.frames, key=_pack(self.key))
        return row


@dataclass(eq=False)
class _Entry:
    id: str
    heard: tuple
    corrected: tuple
    count: int = 1
    weight: float = 1.0
    order: int = 0
    examples: list = field(default_factory=list)
    rejects: list = field(default_factory=list)
    # Words around the span in the latest corrected sentence, for display only.
    # (before, after, cut_before, cut_after), or None for older entries.
    context: tuple | None = None

    @property
    def support(self):
        return min(1.25, 0.5 + 0.3 * self.weight) if self.weight >= 1 else 0.8 * self.weight


@dataclass(eq=False)
class _Hit:
    entry: _Entry
    start: int
    end: int
    strength: float

    @property
    def value(self):
        return self.strength * self.entry.support


def _agreement(example, left, right):
    """Share of sides that agree. A shared sentence edge counts for half."""
    score = 0.0
    for mine, other in ((example.left, left), (example.right, right)):
        if mine == other:
            score += 0.5 if mine else 0.25
    return score


def _anchored(example, left, right):
    return bool(left and example.left == left) or bool(right and example.right == right)


def _ramp(sim, gate):
    return 0.0 if sim < gate else 0.4 + 0.6 * min(1.0, (sim - gate) / RAMP)


def _closeness(a, b):
    return float((a.key * b.key).sum(1).mean())


class CorrectionMemory:
    def __init__(self, path: Path):
        self.path = Path(path)
        self._entries: list[_Entry] = []
        self._clock = 0
        self._recent = None
        self._load()

    # ------------------------------------------------------------ storage

    def _load(self):
        self._entries, self._clock, self._recent = [], 0, None
        try:
            if self.path.stat().st_size > MAX_FILE:
                return
            data = json.loads(self.path.read_bytes())
            if not isinstance(data, dict) or data.get("version") != VERSION:
                return
            rows = data["entries"]
            if not isinstance(rows, list) or len(rows) > MAX_ENTRIES:
                return
            entries = [_parse(row) for row in rows]
            if len({e.id for e in entries}) != len(entries):
                return
            if len({(e.heard, e.corrected) for e in entries}) != len(entries):
                return
        except (OSError, ValueError, TypeError, KeyError, RecursionError, OverflowError, binascii.Error):
            return
        self._entries = sorted(entries, key=lambda e: e.order)
        self._clock = max((e.order for e in entries), default=0)

    def _save(self):
        self._recent = None
        if not self._entries:
            self.path.unlink(missing_ok=True)
            return
        body = json.dumps(dict(version=VERSION, entries=[dict(
            id=e.id, heard=" ".join(e.heard), corrected=" ".join(e.corrected), count=e.count,
            weight=round(e.weight, 4), order=e.order,
            examples=[x.dump() for x in e.examples], rejects=[x.dump() for x in e.rejects],
            **({"context": [" ".join(e.context[0]), " ".join(e.context[1]), *e.context[2:]]}
               if e.context else {}),
        ) for e in self._entries]), separators=(",", ":")).encode()
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        handle, name = tempfile.mkstemp(dir=self.path.parent, prefix=".corrections-")
        try:
            with os.fdopen(handle, "wb") as out:
                os.fchmod(out.fileno(), 0o600)
                out.write(body)
                out.flush()
                os.fsync(out.fileno())
            os.replace(name, self.path)
        except BaseException:
            Path(name).unlink(missing_ok=True)
            raise

    def _commit(self, before):
        try:
            self._save()
        except OSError:
            self._entries, self._clock = before
            self._recent = None
            raise

    def _snapshot(self):
        return copy.deepcopy(self._entries), self._clock

    def _tick(self):
        self._clock += 1
        return self._clock

    # ------------------------------------------------------------ queries

    def entries(self) -> list[dict]:
        return [dict(id=e.id, heard=" ".join(e.heard), corrected=" ".join(e.corrected), count=e.count)
                for e in sorted(self._entries, key=lambda e: -e.order)]

    def listing(self) -> list[dict]:
        """`entries` with the sentence each came from, for the user to review.

        Older entries only kept the word on either side, so their context is
        marked as cut wherever that word exists.
        """
        rows = self.entries()
        for row, e in zip(rows, sorted(self._entries, key=lambda e: -e.order)):
            if e.context:
                before, after, cut_before, cut_after = e.context
            else:
                x = e.examples[-1]
                before, after = words(x.left), words(x.right)
                cut_before, cut_after = bool(before), bool(after)
            row.update(before=" ".join(before), after=" ".join(after),
                       cut_before=cut_before, cut_after=cut_after)
        return rows

    def remove(self, entry_id: str) -> bool:
        keep = [e for e in self._entries if e.id != entry_id]
        if len(keep) == len(self._entries):
            return False
        before = self._snapshot()
        self._entries = keep
        self._commit(before)
        return True

    def clear(self) -> None:
        before = self._snapshot()
        self._entries = []
        self._commit(before)

    def _view(self, features):
        """Reuse the projection while one reading's candidates are scored."""
        if features is None:
            return None
        try:
            x = np.asarray(features)
            mark = (x.shape, hashlib.blake2b(np.ascontiguousarray(x).tobytes(), digest_size=12).digest())
        except Exception:
            return None
        if self._recent is None or self._recent[0] != mark:
            self._recent = (mark, _clip(features), {})
        return self._recent

    def _strength(self, entry, clip, text, start, end, *, floor=None):
        """How well `entry` fits text[start:end], in 0..1.

        `floor` replaces the usual gate when the misreading itself is new.
        """
        left, right = _sides(text, start, end)
        gapped = not entry.heard or not entry.corrected
        common = _common(entry.corrected or entry.heard)
        extra = (COMMON_EXTRA if common else 0.0) + (GAP_EXTRA if gapped else 0.0)
        if not gapped and not common and floor is None:
            like = _likeness("".join(entry.heard), "".join(entry.corrected))
            extra += UNLIKE_EXTRA * max(0.0, 1 - like / 0.5)
        extra -= SUPPORT_RELIEF * min(3.0, max(0.0, entry.weight - 1))
        seen = [x for x in entry.examples if x.key is not None]
        best = 0.0
        if clip is not None and seen:
            center = clip.where(text, start, end)[0]
            for x in seen:
                agree = _agreement(x, left, right)
                if gapped and (agree < 0.75 or not _anchored(x, left, right)):
                    continue
                gate = (GATE if floor is None else floor) + extra - CONTEXT_RELIEF * agree
                if x.loose:
                    gate += LOOSE_EXTRA
                if (not left and not x.left) or (not right and not x.right):
                    gate += BOUNDARY_EXTRA
                best = max(best, _ramp(clip.match(x, center), gate))
            if best and entry.rejects:
                closest = max(clip.match(x, center) for x in seen)
                if any(x.key is not None and clip.match(x, center) >= closest - 0.02
                       for x in entry.rejects):
                    best = 0.0
            return best
        if floor is not None:
            return 0.0
        # Without visual evidence only the identical surroundings count.
        if any((x.left, x.right) == (left, right) for x in entry.examples):
            best = TEXT_ONLY
        if any((x.left, x.right) == (left, right) for x in entry.rejects):
            best = 0.0
        return best

    def _hit(self, entry, clip, text, start, end, **kw):
        strength = self._strength(entry, clip, text, start, end, **kw)
        return _Hit(entry, start, end, strength) if strength > 0 else None

    def _present(self, entry, clip, text):
        """Places where `text` already reads the corrected way."""
        hits = []
        if entry.corrected:
            for i in _find(text, entry.corrected):
                hit = self._hit(entry, clip, text, i, i + len(entry.corrected))
                if hit:
                    hits.append(hit)
        else:
            for i in self._gaps(entry, text):
                left, right = _sides(text, i, i)
                if not any((x.left, x.right) == (left, right) for x in entry.examples):
                    continue
                hit = self._hit(entry, clip, text, i, i)
                if hit:
                    hits.append(hit)
        return hits

    @staticmethod
    def _gaps(entry, text):
        lefts = {x.left for x in entry.examples if x.left}
        rights = {x.right for x in entry.examples if x.right}
        return [i for i in range(len(text) + 1)
                if (i and text[i - 1] in lefts) or (i < len(text) and text[i] in rights)]

    def _applicable(self, entry, clip, text, *, transfer=False):
        """Places where applying `entry` would change `text`."""
        hits = []
        if entry.heard:
            for i in _find(text, entry.heard):
                j = i + len(entry.heard)
                # Only offer a removal that `bias` can recognize afterwards.
                if not entry.corrected and _sides(text, i, j) not in {
                        (x.left, x.right) for x in entry.examples}:
                    continue
                hit = self._hit(entry, clip, text, i, j)
                if hit:
                    hits.append(hit)
            if transfer and entry.corrected and not hits and clip is not None:
                hits = self._transfer(entry, clip, text)
        else:
            n = len(entry.corrected)
            for i in self._gaps(entry, text):
                if text[i:i + n] == entry.corrected or (i >= n and text[i - n:i] == entry.corrected):
                    continue
                hit = self._hit(entry, clip, text, i, i)
                if hit:
                    hits.append(hit)
        return hits

    def _transfer(self, entry, clip, text):
        """Offer the corrected words where a different misreading sits in the same look."""
        if _common(entry.corrected) or _find(text, entry.corrected):
            return []
        target = "".join(entry.corrected)
        best = None
        for n in sorted({len(entry.heard), len(entry.corrected)}):
            for i in range(len(text) - n + 1):
                window = text[i:i + n]
                left, right = _sides(text, i, i + n)
                framed = any(_agreement(x, left, right) >= 0.75 for x in entry.examples)
                if not framed and (_common(window) or _likeness("".join(window), target) < 0.6):
                    continue
                hit = self._hit(entry, clip, text, i, i + n,
                                floor=TRANSFER_GATE if framed else TRANSFER_GATE + 0.1)
                if hit:
                    hit.strength *= 0.8
                    if best is None or hit.strength > best.strength:
                        best = hit
        return [best] if best else []

    def _changes(self, clip, text, *, transfer=True):
        hits = [h for e in self._entries for h in self._applicable(e, clip, text, transfer=transfer)]
        hits.sort(key=lambda h: (-h.value, -h.entry.order))
        return hits

    @staticmethod
    def _overlap(a, b):
        if a.start == a.end and b.start == b.end:
            return a.start == b.start
        if a.start == a.end:
            return b.start < a.start < b.end
        if b.start == b.end:
            return a.start < b.start < a.end
        return a.start < b.end and b.start < a.end

    def _choose(self, hits):
        chosen = []
        for h in hits:
            if not any(self._overlap(h, c) for c in chosen):
                chosen.append(h)
        return chosen

    @staticmethod
    def _apply(text, hits):
        out = list(text)
        for h in sorted(hits, key=lambda h: (-h.start, -h.end)):
            out[h.start:h.end] = h.entry.corrected
        return " ".join(out)

    def propose(self, text: str, features) -> list[str]:
        source = words(text)
        if not source or not self._entries:
            return []
        view = self._view(features)
        clip = view[1] if view else None
        hits = self._changes(clip, source)
        if not hits:
            return []
        chosen = self._choose(hits)
        options = [chosen] + [[h] for h in hits]
        original, result = " ".join(source), []
        floor = self.bias(original, features)
        for group in options:
            phrase = self._apply(source, group)
            if phrase and phrase != original and phrase not in result:
                value = self.bias(phrase, features)
                if value > floor or value == MAX_BIAS:
                    result.append(phrase)
            if len(result) == MAX_PROPOSALS:
                break
        return result

    def _credit(self, clip, text):
        hits = [h for e in self._entries for h in self._present(e, clip, text)]
        hits.sort(key=lambda h: (-h.value, -h.entry.order))
        return self._choose(hits)

    def bias(self, text: str, features) -> float:
        source = words(text)
        if not source or not self._entries:
            return 0.0
        view = self._view(features)
        clip, memo = (view[1], view[2]) if view else (None, {})
        if source in memo:
            return memo[source]
        unit = float(np.clip(WORD_BIAS / len(source), *SPAN_BIAS))
        total = sum(unit * h.value * (1 + 0.5 * (max(len(h.entry.heard), len(h.entry.corrected)) - 1))
                    for h in self._credit(clip, source))
        memo[source] = float(min(MAX_BIAS, max(0.0, total)))
        return memo[source]

    # ------------------------------------------------------------ learning

    def _example(self, clip, text, start, end):
        left, right = (w if len(w) <= MAX_WORD else "" for w in _sides(text, start, end))
        if clip is None:
            return _Example(left, right)
        center, frames = clip.where(text, start, end)
        return _Example(left, right, frames, clip.key(center, frames))

    @staticmethod
    def _remember(pool, example, limit):
        for k, old in enumerate(pool):
            if example.key is None:
                same = old.key is None and (old.left, old.right) == (example.left, example.right)
            else:
                same = old.key is not None and _closeness(old, example) > 0.9
            if same:
                example.loose = example.loose and old.loose
                del pool[k]
                break
        pool.append(example)
        del pool[:-limit]

    def _weaken(self, entry, amount, reject=None):
        entry.weight -= amount
        if entry.weight <= 0.05:
            self._entries.remove(entry)
            return
        if reject is not None:
            self._remember(entry.rejects, reject, MAX_REJECTS)

    def _reinforce(self, entry, amount, example):
        entry.count += 1
        entry.weight = min(MAX_WEIGHT, entry.weight + amount)
        entry.order = self._tick()
        if example.key is not None:
            entry.rejects = [x for x in entry.rejects if x.key is None or _closeness(x, example) < 0.6]
        else:
            entry.rejects = [x for x in entry.rejects
                             if (x.left, x.right) != (example.left, example.right)]
        self._remember(entry.examples, example, MAX_EXAMPLES)

    def _feedback(self, clip, text, allowed=None, skip=()):
        """Treat `text` as approved. With `allowed`, only weaken entries inside that region."""
        changed = False

        def ok(h):
            return h.entry not in skip and (allowed is None or allowed(h.start, h.end))

        good = [h for h in self._credit(clip, text) if ok(h)] if allowed is None else []
        bad = [h for h in self._changes(clip, text, transfer=False) if ok(h)]
        done = set()
        for h in good:
            if id(h.entry) in done:
                continue
            done.add(id(h.entry))
            self._reinforce(h.entry, 0.5, self._example(clip, text, h.start, h.end))
            changed = True
        for h in bad:
            if id(h.entry) in done:
                continue
            done.add(id(h.entry))
            self._weaken(h.entry, 0.5, self._example(clip, text, h.start, h.end))
            changed = True
        return changed

    def confirm(self, heard: str, features) -> None:
        text = words(heard)
        if not text or not self._entries:
            return
        before = self._snapshot()
        self._recent = None
        if self._feedback(_clip(features), text):
            self._commit(before)

    def record(self, heard: str, corrected: str, features, hidden=("", "")) -> int:
        """`hidden` is text at each end of `corrected` to leave out of the saved sentence."""
        source, target = words(heard), words(corrected)
        unseen = (len(words(hidden[0])), len(words(hidden[1])))
        if not source or not target:
            return 0
        if source == target:
            self.confirm(heard, features)
            return 0
        clip = _clip(features)
        before = self._snapshot()
        self._recent = None
        spans, kept = _edits(source, target)
        spans = [s for s in spans if all(len(w) <= MAX_WORD for w in source[s[0]:s[1]] + target[s[2]:s[3]])]
        # Prefer the most distinctive spans when a reading was wrong throughout.
        spans = sorted(sorted(spans, key=lambda s: -sum(
            len(w) for w in target[s[2]:s[3]] or source[s[0]:s[1]]))[:MAX_PER_RECORD])

        touched: list[_Entry] = []
        fresh: list[_Entry] = []
        taught: list[_Entry] = []
        for i0, i1, j0, j1, loose in spans:
            wrong, right = source[i0:i1], target[j0:j1]
            example = self._example(clip, target, j0, j1)
            example.loose = loose
            if (not wrong or not right) and not (example.left or example.right):
                continue
            if self._contradict(clip, source, target, (i0, i1, j0, j1), example, touched, fresh):
                continue
            entry = next((e for e in self._entries if e.heard == wrong and e.corrected == right), None)
            if entry is None:
                entry = _Entry(secrets.token_hex(6), wrong, right, order=self._tick(), examples=[example],
                               context=_context(target, j0, j1, unseen))
                self._entries.append(entry)
                fresh.append(entry)
            elif entry not in fresh and entry not in taught:
                self._reinforce(entry, 1.0, example)
                entry.context = _context(target, j0, j1, unseen)
                taught.append(entry)
            else:
                self._remember(entry.examples, example, MAX_EXAMPLES)
            if entry not in touched:
                touched.append(entry)

        # Words the user left alone were right, so entries that would change them lose ground.
        same = {j for _, j in kept}
        quiet = self._feedback(clip, target, lambda a, b: a < b and all(k in same for k in range(a, b)),
                               skip=touched)
        if len(self._entries) > MAX_ENTRIES:
            ranked = sorted(self._entries, key=lambda e: (e in touched, e.weight >= 2, e.order))
            drop = {id(e) for e in ranked[:len(self._entries) - MAX_ENTRIES]}
            self._entries = [e for e in self._entries if id(e) not in drop]
        if touched or quiet:
            self._commit(before)
        return len(touched)

    def _contradict(self, clip, source, target, span, example, touched, fresh):
        """Settle conflicts with earlier entries. True when the edit only undoes one."""
        i0, i1, j0, j1 = span
        wrong, right = source[i0:i1], target[j0:j1]
        undone = False
        for entry in list(self._entries):
            if entry in fresh or (entry.heard, entry.corrected) == (wrong, right):
                continue
            if (entry.heard, entry.corrected) == (right, wrong):
                # The user is reversing this entry on input it would act on.
                if self._alike(entry, example):
                    self._weaken(entry, 1.0, example)
                    undone = True
                    if entry not in touched:
                        touched.append(entry)
            elif wrong and entry.heard == wrong:
                # Same misreading, different answer for the same look.
                if self._alike(entry, example):
                    self._weaken(entry, 0.75 if entry.weight > 1 else 1.0, example)
                    if entry not in touched:
                        touched.append(entry)
            elif entry.corrected and i0 < i1:
                # An applied correction the user replaced with something else.
                for h in self._present(entry, clip, source):
                    if h.start < i1 and i0 < h.end and not _find(target, entry.corrected):
                        self._weaken(entry, 1.0, self._example(clip, source, h.start, h.end))
                        if entry not in touched:
                            touched.append(entry)
                        break
        return undone

    @staticmethod
    def _alike(entry, example):
        for x in entry.examples:
            if x.key is not None and example.key is not None:
                if _closeness(x, example) >= GATE + 0.1:
                    return True
            elif (x.left, x.right) == (example.left, example.right):
                return True
        return False


def _span(value):
    if not isinstance(value, str) or len(value) > MAX_WORDS * (MAX_WORD + 1):
        raise ValueError
    span = words(value)
    if " ".join(span) != value or len(span) > MAX_WORDS or any(len(w) > MAX_WORD for w in span):
        raise ValueError
    return span


def _side(value):
    span = _span(value)
    if len(span) > 1:
        raise ValueError
    return value


def _int(value, low, high):
    if type(value) is not int or not low <= value <= high:
        raise ValueError
    return value


def _examples(rows, limit):
    if not isinstance(rows, list) or len(rows) > limit:
        raise ValueError
    out = []
    for row in rows:
        if not isinstance(row, dict):
            raise ValueError
        x = _Example(_side(row["left"]), _side(row["right"]))
        x.loose = row.get("loose", False)
        if type(x.loose) is not bool:
            raise ValueError
        if "key" in row:
            x.key, x.frames = _unpack(row["key"]), _int(row["frames"], 1, MAX_SPAN_FRAMES)
        out.append(x)
    return out


def _parse(row):
    if not isinstance(row, dict):
        raise ValueError
    key = row["id"]
    if not isinstance(key, str) or not re.fullmatch(r"[0-9a-f]{1,16}", key):
        raise ValueError
    heard, corrected = _span(row["heard"]), _span(row["corrected"])
    weight = row["weight"]
    if heard == corrected or type(weight) not in (int, float) or not 0 < weight <= MAX_WEIGHT:
        raise ValueError
    entry = _Entry(key, heard, corrected, _int(row["count"], 1, 10**9), float(weight),
                   _int(row["order"], 0, 10**15),
                   _examples(row["examples"], MAX_EXAMPLES), _examples(row["rejects"], MAX_REJECTS))
    if not entry.examples:
        raise ValueError
    entry.context = _parse_context(row.get("context"))
    return entry


def _parse_context(value):
    """Display text is optional. A bad value never costs the user their entries."""
    if not isinstance(value, list) or len(value) != 4:
        return None
    sides = []
    for text in value[:2]:
        if not isinstance(text, str) or len(text) > MAX_CONTEXT * (MAX_WORD + 1):
            return None
        side = words(text)
        if " ".join(side) != text or len(side) > MAX_CONTEXT or any(len(w) > MAX_WORD for w in side):
            return None
        sides.append(side)
    if any(type(cut) is not bool for cut in value[2:]):
        return None
    return (*sides, *value[2:])
