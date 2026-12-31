"""Private FLARE + Qwen3.5 worker. One Mac client over inherited pipes, no network service."""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path
from typing import BinaryIO

import numpy as np

ROOT = Path(__file__).resolve().parent
SIDE = 88
PAIR_SIZE = SIDE * SIDE * 2
MIN_FRAMES, MAX_FRAMES = 10, 200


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


class LiveReader:
    """FLARE's native attention decoder supplies every word, including drafts."""

    def __init__(self, root: Path):
        from plain import Plain
        from rerank import Reranker
        from visual import Visual

        self.visual = Visual(root / "visual.safetensors")
        self.decoder = Plain(root / "visual.safetensors")
        self.reranker = Reranker(root / "qwen35-9b")

    def transcribe(self, lips, face, *, refine=True) -> str:
        if not motion_gate(lips):
            return ""
        features = self.visual.encode(lips, face=face)
        if not refine:
            draft = self.decoder.decode(features, beam=6)
            return "" if "<unk>" in draft else " ".join(draft.split())
        candidates = self.decoder.candidates(features, beam=12)
        if not candidates:
            return ""
        adjusted = self.visual.encode(alternate_view(lips), face=alternate_view(face))
        candidates.extend(self.decoder.candidates(adjusted, beam=12))
        return self.reranker.select(candidates)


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


def serve(reader, source: BinaryIO, sink: BinaryIO):
    """Bounded JSON header, then exactly N raw pairs. Replies contain no image data."""
    def reply(**fields):
        sink.write(json.dumps(fields, ensure_ascii=False).encode() + b"\n")
        sink.flush()

    reply(ready=True)
    while header := source.readline(513):
        try:
            if len(header) > 512 or not header.endswith(b"\n"):
                raise ValueError
            request = json.loads(header, object_pairs_hook=_unique_fields)
            if not isinstance(request, dict) or request.keys() - {"frames", "preview"}:
                raise ValueError
            count = request.get("frames")
            preview = request.get("preview", False)
            if (type(count) is not int or not MIN_FRAMES <= count <= MAX_FRAMES
                    or type(preview) is not bool):
                raise ValueError
            size = count * PAIR_SIZE
            payload = source.read(size)
            if len(payload) != size:
                raise ValueError
        except ValueError:
            reply(error="Invalid or interrupted capture.")
            return
        started = time.perf_counter()
        try:
            text = reader.transcribe(*unpack(payload), refine=not preview)
        except Exception as exc:
            # No user content, paths, or hypotheses in logs.
            print("Reading failed:", type(exc).__name__, file=sys.stderr, flush=True)
            reply(error="The local reader failed. Try again.")
            return
        finally:
            del payload
        reply(text=text, ms=round(1000 * (time.perf_counter() - started)))
        del text


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--models", type=Path, default=ROOT / "models")
    args = parser.parse_args()
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", TOKENIZERS_PARALLELISM="false")
    serve(LiveReader(args.models), sys.stdin.buffer, sys.stdout.buffer)


if __name__ == "__main__":
    main()
