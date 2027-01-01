"""Private FLARE + Qwen3.5 worker. One Mac client over inherited pipes, no network service."""
from __future__ import annotations

import argparse
from collections import OrderedDict
from dataclasses import dataclass
import io
import json
import math
import os
import secrets
import select
import sys
import time
from pathlib import Path
from typing import BinaryIO

import numpy as np

ROOT = Path(__file__).resolve().parent
SIDE = 88
PAIR_SIZE = SIDE * SIDE * 2
MIN_FRAMES, MAX_FRAMES = 10, 320
# MLX otherwise keeps freed GPU buffers for every clip length it has seen.
GPU_CACHE_BYTES = 1 << 30
# Seconds without a request before draft crops are forgotten.
STREAM_IDLE_SECONDS = 10
CORRECTIONS = Path.home() / "Library" / "Application Support" / "LipSync" / "Corrections.json"
RECENT_READINGS = 16
MAX_FEEDBACK_READINGS, MAX_ID, MAX_FEEDBACK_BYTES = 8, 16, 4096
MAX_LIST_BYTES = 12_000   # per page
MAX_LIST_OFFSET = 10_000
PROPOSE_FROM, MAX_PROPOSALS, MAX_BIAS = 3, 4, 3.0


def unpack(payload: bytes) -> tuple[np.ndarray, np.ndarray]:
    n, tail = divmod(len(payload), PAIR_SIZE)
    if tail or not MIN_FRAMES <= n <= MAX_FRAMES:
        raise ValueError("Invalid paired clip")
    # Wire order is face, lips. Local encoder accepts lips first.
    pair = np.frombuffer(payload, np.uint8).reshape(n, 2, SIDE, SIDE)
    return pair[:, 1], pair[:, 0]


def motion_gate(lips: np.ndarray) -> bool:
    """Reject static holds, near-black clips, and changes affecting the entire crop.

    Conservative heuristic for aligned mouth crops. Never remove individual frames,
    including closed lips, from an accepted phrase.
    """
    if lips.ndim != 3 or lips.shape[1:] != (SIDE, SIDE) or not MIN_FRAMES <= len(lips) <= MAX_FRAMES:
        return False
    # Pool sensor noise and compare 120 ms apart. Remove global exposure flicker.
    small = lips.reshape(len(lips), 22, 4, 22, 4).mean(axis=(2, 4), dtype=np.float32)
    mouth = small[:, 7:15, 4:18]
    if np.percentile(mouth, 95) - np.percentile(mouth, 5) < 14:
        return False
    # Sensor noise and corrupted buffers can have plenty of motion without
    # any coherent detail. Compare frame-to-frame change to spatial structure.
    change = np.abs(np.diff(mouth, axis=0)).mean()
    structure = np.abs(np.diff(mouth, axis=1)).mean() + np.abs(np.diff(mouth, axis=2)).mean()
    if change > 0.42 * structure:
        return False
    delta = small[3:] - small[:-3]
    delta -= np.median(delta, axis=(1, 2), keepdims=True)
    mag = np.abs(delta)
    inner = mag[:, 7:15, 4:18].mean(axis=(1, 2))
    outer = np.concatenate((mag[:, :4], mag[:, -4:]), axis=1).mean(axis=(1, 2))
    # A few sustained, localized changes are enough even in a longer hold.
    return bool(np.count_nonzero((inner > 2.3) & (inner > 1.15 * outer + 0.65)) >= 3)


def alternate_view(clip):
    """Use fixed gain per utterance to preserve relative frame brightness."""
    gain = np.clip(42 / max(clip.std(), 1), .8, 1.25)
    enhanced = (clip.astype(np.float32) - clip.mean()) * gain + 107
    scaled = np.rint(np.clip(enhanced, 0, 255)).astype(np.uint8)
    return np.pad(scaled, ((3, 3), (0, 0), (0, 0)), mode='edge')


def _compact(features):
    """Detached float32 copy for the correction memory, which never imports MLX."""
    if not isinstance(features, np.ndarray):
        import mlx.core as mx
        features = features.astype(mx.float32)
    return np.array(features, dtype=np.float32)


@dataclass
class Reading:
    """One final reading with the evidence the learning path needs."""
    text: str = ""
    confidence: float = 0.0
    low: bool = False
    features: np.ndarray | None = None


def _log(what, exc):
    # No user content, paths, or hypotheses in logs.
    print(what + ":", type(exc).__name__, file=sys.stderr, flush=True)


def _adjustment(memory, text, features):
    value = float(memory.bias(text, features))
    return max(-MAX_BIAS, min(MAX_BIAS, value)) if math.isfinite(value) else 0.0


class LiveReader:
    """FLARE's native attention decoder supplies every word, including drafts."""
    streams = None

    def __init__(self, root: Path):
        import mlx.core as mx
        from plain import Plain
        from rerank import Reranker
        from visual import StreamCache, Visual

        mx.set_cache_limit(GPU_CACHE_BYTES)
        self.visual = Visual(root / "visual.safetensors")
        self.streams = StreamCache(self.visual)
        self.decoder = Plain(root / "visual.safetensors")
        self.reranker = Reranker(root / "qwen35-9b")

    def _encode(self, lips, face, *, draft=False):
        """Encode the original views. Drafts leave features for the next, longer request."""
        cache = self.streams
        if cache is not None and cache.visual is self.visual:
            return cache.encode(lips, face, keep=draft)
        self._forget()
        return self.visual.encode(lips, face=face)

    def _forget(self):
        if self.streams is not None:
            self.streams.clear()

    def idle(self):
        """Forget the crops of a draft that no final request followed."""
        self._forget()

    def transcribe(self, lips, face, *, refine=True) -> str:
        if not motion_gate(lips):
            if refine:
                self._forget()
            return ""
        features = self._encode(lips, face, draft=not refine)
        if not refine:
            draft = self.decoder.decode(features, beam=6)
            return "" if "<unk>" in draft else " ".join(draft.split())
        candidates = self.decoder.candidates(features, beam=12)
        if not candidates:
            return ""
        adjusted = self.visual.encode(alternate_view(lips), face=alternate_view(face))
        candidates.extend(self.decoder.candidates(adjusted, beam=12))
        return self.reranker.select(candidates)

    def evidence(self, lips, face=None):
        """Encode and search both views once. `choose` can then reuse the result."""
        if not motion_gate(lips):
            self._forget()
            return None
        features = self._encode(lips, face)
        first = list(self.decoder.candidates(features, beam=12))
        adjusted, second = None, []
        if first:
            adjusted = self.visual.encode(alternate_view(lips),
                                          face=None if face is None else alternate_view(face))
            second = list(self.decoder.candidates(adjusted, beam=12))
        compact = _compact(features)
        return dict(features=features, adjusted=adjusted, first=first, second=second, compact=compact)

    def read(self, lips, face=None, memory=None) -> Reading:
        """Final reading with confidence. A correction memory may add phrases, which FLARE scores."""
        evidence = self.evidence(lips, face)
        return Reading() if evidence is None else self.choose(evidence, memory)

    def choose(self, evidence, memory=None) -> Reading:
        import confidence

        first, second, compact = evidence["first"], evidence["second"], evidence["compact"]
        candidates = first + second
        if not candidates:
            return Reading(features=compact)
        extra, bias, keep, scores = [], {}, set(), {}
        if memory is not None:
            try:
                if memory.entries():
                    _, ranked = self.reranker.rank(candidates, known=scores)
                    extra, bias, keep = self._learned(evidence, candidates, ranked, memory)
            except Exception as exc:
                _log("Corrections skipped", exc)
                extra, bias, keep = [], {}, set()
        text, rows = self.reranker.rank(candidates + extra, bias, keep, scores)
        if not text:
            return Reading(features=compact)
        value = confidence.estimate(confidence.signals(text, first, second, rows))
        value = round(min(1.0, max(0.0, float(value))), 3)
        return Reading(text, value, confidence.is_low(value), compact)

    def _learned(self, evidence, candidates, ranked, memory):
        """Force-score proposed phrases and collect bias for every candidate."""
        from plain import normalize
        from rerank import shortlist, total

        compact = evidence["compact"]
        known = dict(shortlist(candidates, count=None))
        # Corrections are taught against winners. Rewrites of weaker candidates
        # tend to crowd out the right one, so use them only as a fallback.
        proposed = {}
        for row in sorted(ranked, key=lambda row: -total(row))[:PROPOSE_FROM]:
            for phrase in memory.propose(row[0], compact) or ():
                spelled = normalize(phrase) if isinstance(phrase, str) else ""
                if spelled and len(proposed) < MAX_PROPOSALS:
                    proposed.setdefault(spelled, phrase)
            if proposed:
                break
        fresh = [phrase for phrase in proposed if phrase not in known]
        extra = []
        if fresh:
            # Like beam candidates, a proposal keeps its better score of the two views.
            extra = self.decoder.score(evidence["features"], fresh)
            extra = extra + self.decoder.score(evidence["adjusted"], fresh)
        bias = {}
        for text in [*known, *dict(extra)]:
            # Ask about a proposal in the form the memory produced it.
            value = _adjustment(memory, proposed.get(text, text), compact)
            if value:
                bias[text] = value
        return extra, bias, set(proposed)

    def timed(self, lips, face, memory=None, *, learn=False):
        """A final reading for one window of a long stream, with a frame per word."""
        evidence = self.evidence(lips, face)
        if evidence is None:
            return Reading(), []
        if learn:
            reading = self.choose(evidence, memory)
        else:
            candidates = evidence["first"] + evidence["second"]
            reading = Reading(self.reranker.select(candidates) if candidates else "")
        if not reading.text:
            return reading, []
        try:
            from timing import word_times
            times = word_times(self.decoder, evidence["features"], reading.text)
        except Exception as exc:
            # The Mac can still join by position within the window.
            _log("Word timing skipped", exc)
            times = None
        return reading, times


class Reader:
    """Legacy Qwen2.5 decoder for reproducing offline precision studies only."""
    def __init__(self, root: Path, precision: int = 4, beam: int = 3):
        from visual import Visual
        from decoder import Decoder

        self.visual = Visual(root / "visual.safetensors")
        self.decoder = Decoder(root / f"qwen{precision}", root / "adapter.safetensors")
        self.beam = beam

    def transcribe(self, lips, face, *, refine=True) -> str:
        """Preview greedily once. On release compare two complete hypotheses."""
        if not motion_gate(lips):
            return ""
        features = self.visual.encode(lips, face=face)
        result, score = self.decoder.scored(features, beam=self.beam if refine else 1)
        if refine and result:
            adjusted = self.visual.encode(alternate_view(lips), face=alternate_view(face))
            other, quality = self.decoder.scored(adjusted, beam=self.beam)
            if other and quality > score:
                result = other
        return " ".join(result.split()).strip()


def _unique_fields(items):
    fields = dict(items)
    if len(fields) != len(items):
        raise ValueError("Duplicate header field")
    return fields


def open_memory(path: Path):
    from corrections import CorrectionMemory
    return CorrectionMemory(Path(path))


def _key(word):
    return "".join(c for c in word.casefold() if c.isalnum())


def split_correction(heard, corrected):
    """Divide one corrected phrase among the windows that produced `heard`."""
    if len(heard) == 1:
        return [corrected]
    source = [(i, _key(w)) for i, text in enumerate(heard) for w in text.split()]
    target = corrected.split()
    keys = [_key(w) for w in target]
    n, m = len(source), len(keys)
    if not n:
        return [corrected] + [""] * (len(heard) - 1)
    cost = [[0] * (m + 1) for _ in range(n + 1)]
    cost[0] = list(range(m + 1))
    for i in range(1, n + 1):
        cost[i][0] = i
        for j in range(1, m + 1):
            cost[i][j] = min(cost[i-1][j] + 1, cost[i][j-1] + 1,
                             cost[i-1][j-1] + (source[i-1][1] != keys[j-1]))
    # cut[i] is how many corrected words precede source word i.
    cut, i, j = [0] * (n + 1), n, m
    cut[n] = m
    while i:
        if j and cost[i][j] == cost[i-1][j-1] + (source[i-1][1] != keys[j-1]):
            i, j = i - 1, j - 1
        elif cost[i][j] == cost[i-1][j] + 1:
            i -= 1
        else:
            j -= 1
            continue
        cut[i] = j
    cut[0] = 0
    parts, start, index = [], 0, 0
    last = source[-1][0]
    for window, text in enumerate(heard):
        index += len(text.split())
        if not text.split():
            parts.append("")
            continue
        end = m if window == last else cut[index]
        parts.append(" ".join(target[start:end]))
        start = end
    return parts


def restore_edges(heard, kept, part):
    """Put back the words a join dropped, so `part` covers the whole window again."""
    words = heard.split()
    start, end = kept
    return " ".join(words[:start] + part.split() + words[end:])


def _valid_id(value):
    return isinstance(value, str) and 0 < len(value) <= MAX_ID


def check_command(request):
    """Validate a feedback or memory header before any payload is read."""
    if "feedback" in request:
        kind, ids, size = request.get("feedback"), request.get("readings"), request.get("bytes", 0)
        if (request.keys() - {"feedback", "readings", "bytes", "kept"} or kind not in ("correct", "confirm")
                or not isinstance(ids, list) or not 0 < len(ids) <= MAX_FEEDBACK_READINGS
                or not all(map(_valid_id, ids)) or len(set(ids)) != len(ids)
                or type(size) is not int or not 0 <= size <= MAX_FEEDBACK_BYTES
                or (kind == "confirm" and size)):
            raise ValueError
        kept = request.get("kept", [[0, 0]] * len(ids))
        if (not isinstance(kept, list) or len(kept) != len(ids)
                or not all(isinstance(k, list) and len(k) == 2 and all(type(v) is int for v in k)
                           and 0 <= k[0] <= k[1] <= MAX_FRAMES for k in kept)):
            raise ValueError
        return
    action = request.get("memory")
    if action in ("list", "clear") and request.keys() == {"memory"}:
        return
    if action == "list" and request.keys() == {"memory", "offset"}:
        offset = request["offset"]
        if type(offset) is int and 0 <= offset <= MAX_LIST_OFFSET:
            return
    if action == "remove" and request.keys() == {"memory", "id"} and isinstance(request["id"], str):
        return
    raise ValueError


class Learning:
    """Recent readings held in memory only, and the lazily opened correction store."""

    def __init__(self, path=CORRECTIONS, memory=None):
        self.path, self._memory = Path(path), memory
        self.recent = OrderedDict()

    @property
    def memory(self):
        if self._memory is None:
            self._memory = open_memory(self.path)
        return self._memory

    def _writable(self):
        if self._memory is None:
            self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        return self.memory

    def read(self, reader, lips, face, timed=False):
        try:
            memory = self.memory
        except Exception as exc:
            _log("Corrections unavailable", exc)
            memory = None
        if timed:
            reading, times = reader.timed(lips, face, memory, learn=True)
        else:
            reading, times = reader.read(lips, face, memory), None
        key = secrets.token_hex(6)
        self.recent[key] = (reading.text, reading.features)
        while len(self.recent) > RECENT_READINGS:
            self.recent.popitem(last=False)
        extra = dict(confidence=reading.confidence, low=reading.low, reading=key)
        if times is not None:
            extra["times"] = times
        return reading.text, extra

    def handle(self, request, payload=b""):
        if "feedback" in request:
            return self._feedback(request["feedback"], request["readings"], payload, request.get("kept"))
        action = request["memory"]
        try:
            if action == "list":
                return self._list(request.get("offset", 0))
            if action == "remove":
                return dict(ok=bool(self.memory.remove(request["id"])))
            self.memory.clear()
            return dict(ok=True)
        except Exception as exc:
            _log("Corrections failed", exc)
            return dict(entries=[], total=0) if action == "list" else dict(ok=False)

    def _list(self, offset=0):
        """One page, newest first. `next` is the offset of the following page."""
        memory = self.memory
        entries = list(getattr(memory, "listing", memory.entries)())
        shown, used = [], 96
        for entry in entries[offset:]:
            row = dict(id=str(entry["id"]), heard=str(entry["heard"]),
                       corrected=str(entry["corrected"]), count=int(entry["count"]))
            if "before" in entry:
                row.update(before=str(entry["before"]), after=str(entry["after"]),
                           cut_before=bool(entry["cut_before"]), cut_after=bool(entry["cut_after"]))
            used += len(json.dumps(row, ensure_ascii=False).encode()) + 2
            if used > MAX_LIST_BYTES:
                if not shown:
                    raise ValueError("Correction too large to list")
                return dict(entries=shown, total=len(entries), next=offset + len(shown))
            shown.append(row)
        return dict(entries=shown, total=len(entries))

    def _feedback(self, kind, ids, payload, kept=None):
        """`kept` gives the word range of each overlapping window that reached the user."""
        refused = dict(ok=False, learned=0)
        if any(key not in self.recent for key in ids):
            return refused
        windows = [self.recent[key] for key in ids]
        kept = kept or [(0, len(text.split())) for text, _ in windows]
        if any(end > len(text.split()) for (text, _), (_, end) in zip(windows, kept)):
            return refused
        shown = [text if end - start == len(text.split()) else " ".join(text.split()[start:end])
                 for (text, _), (start, end) in zip(windows, kept)]
        try:
            learned = 0
            if kind == "confirm":
                memory = self._writable()
                for (text, features), seen in zip(windows, shown):
                    if seen:
                        memory.confirm(text, features)
            else:
                corrected = " ".join(payload.decode("utf-8").split())
                if not corrected:
                    return refused
                parts = split_correction(shown, corrected)
                memory = self._writable()
                for (text, features), seen, span, part in zip(windows, shown, kept, parts):
                    if text and not seen:
                        continue
                    extra = {}
                    if seen != text:
                        part = restore_edges(text, span, part)
                        # The restored edges were never shown, so keep them out of the saved sentence.
                        if hasattr(memory, "listing"):
                            edge = text.split()
                            extra["hidden"] = (" ".join(edge[:span[0]]), " ".join(edge[span[1]:]))
                    if text or (part and features is not None):
                        learned += int(memory.record(text, part, features, **extra) or 0)
        except UnicodeDecodeError:
            return refused
        except Exception as exc:
            _log("Feedback failed", exc)
            return refused
        # Each reading teaches once, so a repeated message cannot double count.
        for key in ids:
            del self.recent[key]
        return dict(ok=True, learned=learned)


class IdleInput:
    """Buffered pipe input that calls `on_idle` once when no request arrives in time."""

    def __init__(self, fd, on_idle, seconds=STREAM_IDLE_SECONDS):
        self.fd, self.on_idle, self.seconds = fd, on_idle, seconds
        self.raw = io.FileIO(fd, "rb", closefd=False)
        self.pending = bytearray()
        self.armed = False

    def _fill(self, size=65536):
        chunk = self.raw.read(size)
        self.pending += chunk or b""
        return bool(chunk)

    def readline(self, limit):
        if self.armed and not self.pending and not select.select([self.fd], [], [], self.seconds)[0]:
            self.on_idle()
        self.armed = True
        while b"\n" not in self.pending[:limit] and len(self.pending) < limit and self._fill():
            pass
        end = self.pending.find(b"\n", 0, limit)
        return self.read(limit if end < 0 else end + 1, fill=False)

    def read(self, size, fill=True):
        while fill and len(self.pending) < size and self._fill(max(65536, size - len(self.pending))):
            pass
        data = bytes(self.pending[:size])
        del self.pending[:size]
        return data


def serve(reader, source: BinaryIO, sink: BinaryIO, learning=None, memory_only=False):
    """Bounded JSON header, then exactly N raw pairs. Replies contain no image data."""
    learning = learning or Learning()
    def reply(**fields):
        sink.write(json.dumps(fields, ensure_ascii=False).encode() + b"\n")
        sink.flush()

    reply(ready=True)
    while header := source.readline(513):
        try:
            if len(header) > 512 or not header.endswith(b"\n"):
                raise ValueError
            request = json.loads(header, object_pairs_hook=_unique_fields)
            if not isinstance(request, dict):
                raise ValueError
            if memory_only and "memory" not in request:
                raise ValueError
            command = "feedback" in request or "memory" in request
            if command:
                check_command(request)
                size = request.get("bytes", 0)
            else:
                if request.keys() - {"frames", "preview", "learn", "timed"}:
                    raise ValueError
                count = request.get("frames")
                preview = request.get("preview", False)
                learn = request.get("learn", False)
                timed = request.get("timed", False)
                if (type(count) is not int or not MIN_FRAMES <= count <= MAX_FRAMES
                        or type(preview) is not bool or type(learn) is not bool or (learn and preview)
                        or type(timed) is not bool or (timed and preview)):
                    raise ValueError
                size = count * PAIR_SIZE
            payload = source.read(size)
            if len(payload) != size:
                raise ValueError
        except ValueError:
            reply(error="Invalid or interrupted capture.")
            return
        if command:
            reply(**learning.handle(request, payload))
            del payload
            continue
        started = time.perf_counter()
        extra = {}
        try:
            if learn:
                text, extra = learning.read(reader, *unpack(payload), timed=timed)
            elif timed:
                reading, times = reader.timed(*unpack(payload))
                text, extra = reading.text, {} if times is None else dict(times=times)
                del reading, times
            else:
                text = reader.transcribe(*unpack(payload), refine=not preview)
        except Exception as exc:
            # No user content, paths, or hypotheses in logs.
            print("Reading failed:", type(exc).__name__, file=sys.stderr, flush=True)
            reply(error="The local reader failed. Try again.")
            return
        finally:
            del payload
        reply(text=text, ms=round(1000 * (time.perf_counter() - started)), **extra)
        del text


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--models", type=Path, default=ROOT / "models")
    parser.add_argument("--corrections", type=Path, default=CORRECTIONS)
    parser.add_argument("--memory-only", action="store_true",
                        help="manage saved corrections without loading the models")
    args = parser.parse_args()
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", TOKENIZERS_PARALLELISM="false")
    if args.memory_only:
        serve(None, sys.stdin.buffer, sys.stdout.buffer, Learning(args.corrections), memory_only=True)
        return
    reader = LiveReader(args.models)
    serve(reader, IdleInput(sys.stdin.fileno(), reader.idle), sys.stdout.buffer, Learning(args.corrections))


if __name__ == "__main__":
    main()
