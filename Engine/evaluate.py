"""Private, offline paired evaluation of truly mouthed English and idle holds.

    python evaluate.py prompts runs/pilot/manifest.jsonl
    python evaluate.py score runs/pilot/manifest.jsonl

Each line references a sibling <id>.npz with synchronized uint8 'lips' and
'face' arrays [T, 88, 88] plus scalar 'fps'=25. Only aggregate results are
printed. A reference describes what was actually mouthed, never a model hint.
"""
import argparse
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import re
import statistics
import tempfile
from time import perf_counter
import unicodedata

import numpy as np


SILENT = (
    "Please bring the blue folder",
    "I will call after lunch",
    "Can we meet at ten",
    "Leave the package by the door",
    "I need a minute to think",
    "Turn the lights down a little",
    "Do not send the draft yet",
    "The train leaves at six",
    "Maya is waiting outside",
    "Could you read that again",
    "I forgot my water bottle",
    "The new password works now",
    "Pick up some milk and bread",
    "Move the meeting to Friday",
    "We have enough time",
    "I cannot find the receipt",
    "Send me the address please",
    "Take the first left after the bridge",
    "My phone is almost dead",
    "Does this look right to you",
    "The total is fifteen dollars",
    "I am working from home today",
    "Let me know when you arrive",
    "Save a copy for Sam",
    "I would rather walk there",
    "Please close the kitchen window",
    "Bring two chairs upstairs",
    "That was not what I meant",
    "Where did you put the keys",
    "Thanks for checking in",
)
IDLE = (
    "Relax your lips and look straight ahead",
    "Smile and relax",
    "Turn your head a little and back",
    "Look down at the keyboard",
    "Swallow once",
    "Take a breath through your mouth",
    "Raise both eyebrows",
    "Blink and nod",
    "Purse your lips briefly",
    "Open and close your jaw once",
)


def words(text):
    """Split words on punctuation after case folding, so contractions become two words."""
    return re.findall(r"\w+", unicodedata.normalize("NFKC", text).casefold())


def word_errors(reference, hypothesis):
    row = list(range(len(hypothesis) + 1))
    for i, expected in enumerate(reference, 1):
        previous, row = row, [i]
        for j, actual in enumerate(hypothesis):
            row.append(min(previous[j + 1] + 1, row[-1] + 1, previous[j] + (expected != actual)))
    return row[-1]


def prompts(path: Path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if any(path.parent.glob("*.npz")):
        raise FileExistsError("This folder already contains clips. Use a new folder for each study.")
    with path.open("x", encoding="utf-8") as output:
        os.fchmod(output.fileno(), 0o600)
        for mode, items in (("silent", SILENT), ("idle", IDLE)):
            for i, instruction in enumerate(items, 1):
                key = f"{mode[0]}{i:02d}"
                row = dict(id=key, mode=mode, clip=key + ".npz", instruction=instruction,
                           reference=instruction if mode == "silent" else "")
                print(json.dumps(row), file=output)


def load_manifest(path: Path) -> list[dict]:
    rows = []
    seen = set()
    with path.open(encoding="utf-8") as source:
        for number, line in enumerate(source, 1):
            row = json.loads(line)
            if not isinstance(row, dict) or not all(isinstance(row.get(k), str) for k in
                                                    ("id", "mode", "clip", "instruction", "reference")):
                raise ValueError(f"Missing study fields on line {number}")
            key = row["id"]
            if (not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", key) or key.casefold() in seen
                    or row["clip"] != key + ".npz"):
                raise ValueError(f"Invalid or duplicate study ID on line {number}")
            if (row["mode"] not in ("silent", "idle") or not row["instruction"].strip()
                    or (row["mode"] == "silent" and not words(row["reference"]))
                    or (row["mode"] == "idle" and row["reference"])):
                raise ValueError(f"Invalid study prompt on line {number}")
            rows.append(row)
            seen.add(key.casefold())
    if not rows:
        raise ValueError("Empty study manifest")
    return rows


def validate_pair(lips, face):
    if (lips.ndim != 3 or lips.shape[1:] != (88, 88) or not 10 <= len(lips) <= 200
            or lips.shape != face.shape or lips.dtype != np.uint8 or face.dtype != np.uint8):
        raise ValueError("Expected paired uint8 video [T, 88, 88] of 10–200 frames")


def validate_comparison(lips, rgb_lips, rgb_face, flags):
    validate_pair(rgb_lips, rgb_face)
    if (rgb_lips.shape != lips.shape or flags.shape != (len(lips),) or flags.dtype != np.uint8
            or not np.isin(flags, (0, 1, 2, 4, 5, 6)).all()):
        raise ValueError("Invalid camera-only comparison")


def save_clip(manifest: Path, row: dict, lips: np.ndarray, face: np.ndarray, comparison=None):
    """Publish a complete private take without replacing an existing recording."""
    validate_pair(lips, face)
    if row not in load_manifest(manifest):
        raise ValueError("Unknown study prompt")
    target = manifest.parent / row["clip"]
    extras = {}
    if comparison is not None:
        validate_comparison(lips, *comparison)
        extras = dict(zip(("rgb_lips", "rgb_face", "flags"), comparison))
    with tempfile.NamedTemporaryFile(dir=manifest.parent) as tmp:
        np.savez(tmp, lips=lips, face=face, fps=25, **extras)
        tmp.flush()
        os.link(tmp.name, target)


def read_clip(path: Path, *, paired=False):
    if path.is_symlink():
        raise ValueError("A study clip cannot be a symbolic link")
    with np.load(path, allow_pickle=False) as archive:
        columns = {"face", "lips", "fps"}
        extended = columns | {"rgb_lips", "rgb_face", "flags"}
        if set(archive.files) != extended and (paired or set(archive.files) != columns):
            raise ValueError("Expected a study clip containing face, lips and fps")
        fps = archive["fps"]
        if fps.shape != () or fps.item() != 25:
            raise ValueError("Study clips must be sampled at 25 Hz")
        lips, face = archive["lips"], archive["face"]
        validate_pair(lips, face)
        if paired:
            comparison = archive["rgb_lips"], archive["rgb_face"], archive["flags"]
            validate_comparison(lips, *comparison)
            return lips, face, *comparison
    return lips, face


@dataclass
class Score:
    silent: int = 0
    reference_words: int = 0
    errors: int = 0
    exact: int = 0
    abstentions: int = 0
    idle: int = 0
    idle_emissions: int = 0

    def add(self, row, prediction):
        if row["mode"] == "idle":
            self.idle += 1
            self.idle_emissions += int(bool(prediction.strip()))
            return
        reference, hypothesis = words(row["reference"]), words(prediction)
        edits = word_errors(reference, hypothesis)
        self.silent += 1
        self.reference_words += len(reference)
        self.errors += edits
        self.exact += int(not edits)
        self.abstentions += int(not hypothesis)

    def result(self):
        return dict(vars(self),
                    wer_pct=round(100 * self.errors / self.reference_words, 2) if self.reference_words else None,
                    exact_pct=round(100 * self.exact / self.silent, 2) if self.silent else None,
                    idle_emission_pct=round(100 * self.idle_emissions / self.idle, 2) if self.idle else None)


def latency(values):
    ordered = sorted(values)
    return dict(n=len(ordered), median_ms=round(statistics.median(ordered), 2),
                p95_ms=round(ordered[math.ceil(.95 * len(ordered)) - 1], 2))


def compare(rows, read, readers, gate, synchronize):
    """All readers see the same frames, including every idle and rejected hold."""
    names = list(readers)
    raw = {name: Score() for name in names}
    gated = {name: Score() for name in names}
    times = {name: [] for name in names}
    blocked = dict(silent=0, idle=0)
    for i, row in enumerate(rows):
        lips, face = read(row)
        allowed = gate(lips)
        blocked[row["mode"]] += int(not allowed)
        # Rotate order and include the full encode on every path, even when
        # another reader has already computed the same dual-view features.
        offset = i % len(names)
        for name in names[offset:] + names[:offset]:
            synchronize()
            start = perf_counter()
            prediction = readers[name](lips, face)
            synchronize()
            times[name].append(1000 * (perf_counter() - start))
            raw[name].add(row, prediction)
            gated[name].add(row, prediction if allowed else "")
    return dict(motion_gate_rejections=blocked, readers={
        name: dict(raw=raw[name].result(), gated=gated[name].result(),
                   encode_decode=latency(times[name])) for name in names})


def score(manifest: Path, models: Path, precision: int | None = None):
    rows = load_manifest(manifest)
    missing = sum(not (manifest.parent / row["clip"]).is_file() for row in rows)
    if missing:
        raise ValueError(f"Study incomplete. Record {missing} remaining holds before scoring.")
    # The study only needs local files. No labels or recordings go to a model service.
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", TOKENIZERS_PARALLELISM="false")
    if precision is None:
        from runner import LiveReader
        reader = LiveReader(models)
        result, times = Score(), []
        for row in rows:
            lips, face = read_clip(manifest.parent / row["clip"])
            start = perf_counter()
            text = reader.transcribe(lips, face)
            times.append(1000 * (perf_counter() - start))
            result.add(row, text)
        return dict(reader="FLARE + Qwen3.5-9B 4-bit", gated=result.result(),
                    final_ms=latency(times))
    import mlx.core as mx
    from decoder import Decoder
    from plain import Plain
    from runner import motion_gate
    from visual import Visual

    visual = Visual(models / "visual.safetensors")
    plain = Plain(models / "visual.safetensors")
    llm = Decoder(models / f"qwen{precision}", models / "adapter.safetensors")
    readers = {
        "dual_llm": lambda lips, face: llm.decode(visual.encode(lips, face), beam=3),
        "lips_llm": lambda lips, face: llm.decode(visual.encode(lips), beam=3),
        "dual_plain": lambda lips, face: plain.decode(visual.encode(lips, face), beam=6),
    }
    # Warm all three paths before timing so first-use costs don't fall on the
    # first reader. No measured hold or prompt participates in this step.
    warmup = np.full((25, 88, 88), 127, dtype=np.uint8)
    for reader in readers.values():
        reader(warmup, warmup)
    results = compare(rows, lambda row: read_clip(manifest.parent / row["clip"]),
                      readers, motion_gate, mx.synchronize)
    return dict(qwen_bits=precision, llm_beam=3, plain_beam=6, clips=len(rows), fps=25,
                latency_scope="Warm encode and decode for every hold, excluding gate, capture and I/O",
                **results)


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = cli.add_subparsers(dest="command", required=True)
    gen = commands.add_parser("prompts", help="Create the 30 silent and 10 idle pilot prompts")
    gen.add_argument("manifest", type=Path)
    run = commands.add_parser("score", help="Score the installed live reader on existing clips")
    run.add_argument("manifest", type=Path)
    run.add_argument("--models", type=Path, default=Path(__file__).resolve().parent / "models")
    run.add_argument("--precision", type=int, choices=(4, 8, 16), help="Run legacy Qwen2.5 comparison instead")
    args = cli.parse_args()
    try:
        if args.command == "prompts":
            prompts(args.manifest)
        else:
            print(json.dumps(score(args.manifest, args.models, args.precision), indent=2))
    except (OSError, ValueError, KeyError) as exc:
        cli.error(str(exc))


if __name__ == "__main__":
    main()
