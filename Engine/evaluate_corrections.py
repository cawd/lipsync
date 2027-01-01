"""Measure whether corrections learned on some clips improve other clips.

    python evaluate_corrections.py runs/pilot/manifest.jsonl
    python evaluate_corrections.py learn.jsonl --held-out test.jsonl

Without --held-out, clips are dealt into folds. Each fold is scored with a
fresh, temporary memory taught only by the other folds. The user's own
correction store is never opened. Only aggregate results are printed.

Accepts the manifest of evaluate.py, or a manifest.json list of
{"id", "reference"} beside raw 88x88 mouth crops named <id>.gray. The latter
runs without a face view.
"""
import argparse
import json
import os
from pathlib import Path
import re
import tempfile
from time import perf_counter

import numpy as np

import confidence
from evaluate import Score, latency, load_manifest, read_clip, word_errors, words
from paired_stats import paired_stats
from runner import MIN_FRAMES, ROOT, SIDE, Reading, open_memory

MAX_FRAMES = 200  # Same clip limit as evaluate.py.


def load_clips(manifest: Path):
    """Return (rows, read) for either manifest layout. Missing crops are skipped in the raw layout."""
    if manifest.suffix != ".json":
        rows = load_manifest(manifest)
        missing = sum(not (manifest.parent / row["clip"]).is_file() for row in rows)
        if missing:
            raise ValueError(f"Study incomplete. Record {missing} remaining holds before scoring.")
        return rows, lambda row: read_clip(manifest.parent / row["clip"])
    listing = json.loads(manifest.read_text(encoding="utf-8"))
    if not isinstance(listing, list):
        raise ValueError("Expected a list of clips")
    rows, seen = [], set()
    for item in listing:
        if not isinstance(item, dict) or not all(isinstance(item.get(k), str) for k in ("id", "reference")):
            raise ValueError("Each clip needs an id and a reference")
        key = item["id"]
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", key) or key in seen:
            raise ValueError("Invalid or duplicate clip ID")
        seen.add(key)
        path = manifest.parent / (key + ".gray")
        if path.is_symlink() or not path.is_file() or not words(item["reference"]):
            continue
        frames, tail = divmod(path.stat().st_size, SIDE * SIDE)
        if not tail and MIN_FRAMES <= frames <= MAX_FRAMES:
            rows.append(dict(id=key, mode="silent", reference=item["reference"]))
    if not rows:
        raise ValueError("No usable clips beside the manifest")

    def read(row):
        raw = (manifest.parent / (row["id"] + ".gray")).read_bytes()
        return np.frombuffer(raw, np.uint8).reshape(-1, SIDE, SIDE), None
    return rows, read


def observe(reader, rows, read, prefix=""):
    """Run the expensive search once per clip and keep the unbiased reading."""
    clips = []
    for row in rows:
        evidence = reader.evidence(*read(row))
        start = perf_counter()
        base = Reading() if evidence is None else reader.choose(evidence)
        clips.append(dict(row, id=prefix + row["id"], evidence=evidence, base=base,
                          ms=1000 * (perf_counter() - start)))
    return clips


def teach(memory, clips, *, only_low=False):
    """Answer as a user would: confirm exact readings and correct the rest."""
    taught = dict(corrected=0, confirmed=0, learned=0)
    for clip in clips:
        base = clip["base"]
        if clip["mode"] != "silent" or not base.text or (only_low and not base.low):
            continue
        if words(base.text) == words(clip["reference"]):
            memory.confirm(base.text, base.features)
            taught["confirmed"] += 1
        else:
            taught["learned"] += int(memory.record(base.text, clip["reference"], base.features) or 0)
            taught["corrected"] += 1
    return taught


def folds(clips, count):
    if count < 2 or len(clips) < count:
        raise ValueError("Need at least two folds and one clip per fold")
    # A fixed shuffle keeps a repeating manifest order from lining up with the folds.
    order = np.random.default_rng(0).permutation(len(clips))
    clips = [clips[i] for i in order]
    for k in range(count):
        yield ([c for i, c in enumerate(clips) if i % count != k],
               [c for i, c in enumerate(clips) if i % count == k])


def evaluate(reader, splits, make_memory=None, *, only_low=False):
    make_memory = make_memory or open_memory
    before, after = Score(), Score()
    old, new, lengths, times, base_times = {}, {}, {}, [], []
    taught = dict(corrected=0, confirmed=0, learned=0)
    changed = repeated = 0
    for train, held in splits:
        if {c["id"] for c in train} & {c["id"] for c in held}:
            raise ValueError("Learning and held-out clips overlap")
        seen = {" ".join(words(c["reference"])) for c in train if c["mode"] == "silent"}
        with tempfile.TemporaryDirectory(prefix="lipsync-eval-") as folder:
            memory = make_memory(Path(folder) / "Corrections.json")
            for key, value in teach(memory, train, only_low=only_low).items():
                taught[key] += value
            for clip in held:
                base = clip["base"]
                start = perf_counter()
                result = base if clip["evidence"] is None else reader.choose(clip["evidence"], memory)
                times.append(1000 * (perf_counter() - start))
                base_times.append(clip["ms"])
                before.add(clip, base.text)
                after.add(clip, result.text)
                changed += result.text != base.text
                if clip["mode"] == "silent":
                    reference = words(clip["reference"])
                    repeated += " ".join(reference) in seen
                    lengths[clip["id"]] = len(reference)
                    old[clip["id"]] = word_errors(reference, words(base.text))
                    new[clip["id"]] = word_errors(reference, words(result.text))
    if not lengths:
        raise ValueError("No held-out speech clips")
    return dict(teaching=taught, held_out_repeats_of_taught_phrases=repeated, changed=changed,
                before=before.result(), after=after.result(),
                after_minus_before=paired_stats(new, old, lengths),
                select_ms=dict(before=latency(base_times), after=latency(times)))


def replay(reader, clips, make_memory=None):
    """Teach each wrong reading alone and reread the same clip. A sanity check, not generalization."""
    make_memory = make_memory or open_memory
    before, after = Score(), Score()
    better = worse = 0
    with tempfile.TemporaryDirectory(prefix="lipsync-eval-") as folder:
        memory = make_memory(Path(folder) / "Corrections.json")
        for clip in clips:
            reference, heard = words(clip["reference"]), words(clip["base"].text)
            if clip["mode"] != "silent" or not heard or heard == reference:
                continue
            memory.clear()
            teach(memory, [clip])
            result = reader.choose(clip["evidence"], memory).text
            before.add(clip, clip["base"].text)
            after.add(clip, result)
            change = word_errors(reference, words(result)) - word_errors(reference, heard)
            better += change < 0
            worse += change > 0
    return dict(before=before.result(), after=after.result(), better=better, worse=worse)


def calibration(clips):
    samples = [(c["base"].confidence, c["reference"], c["base"].text)
               for c in clips if c["mode"] == "silent" and c["base"].text]
    return confidence.report(samples)


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("manifest", type=Path)
    cli.add_argument("--held-out", type=Path, help="Score this manifest after learning from the first")
    cli.add_argument("--folds", type=int, default=2)
    cli.add_argument("--limit", type=int, help="Use only the first N clips of each manifest")
    cli.add_argument("--only-low", action="store_true", help="Learn only from low-confidence readings")
    cli.add_argument("--replay", action="store_true", help="Also reread each clip after its own correction")
    cli.add_argument("--confidence-only", action="store_true", help="Only check the confidence threshold")
    cli.add_argument("--models", type=Path, default=ROOT / "models")
    args = cli.parse_args()
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", TOKENIZERS_PARALLELISM="false")
    try:
        if args.limit is not None and args.limit < 1:
            raise ValueError("--limit must be positive")
        if args.held_out and args.held_out.resolve() == args.manifest.resolve():
            raise ValueError("Learning and held-out manifests must differ")
        sources = [load_clips(args.manifest)] + ([load_clips(args.held_out)] if args.held_out else [])
        if not args.confidence_only:
            with tempfile.TemporaryDirectory(prefix="lipsync-eval-") as folder:
                open_memory(Path(folder) / "Corrections.json")
        from runner import LiveReader
        reader = LiveReader(args.models)
        sets = [observe(reader, rows[:args.limit], read, f"{i}/") for i, (rows, read) in enumerate(sources)]
        result = dict(confidence=calibration([c for group in sets for c in group]))
        if not args.confidence_only:
            splits = [tuple(sets)] if args.held_out else folds(sets[0], args.folds)
            result.update(evaluate(reader, splits, only_low=args.only_low))
            if args.replay:
                result["replay"] = replay(reader, [c for group in sets for c in group])
        print(json.dumps(result, indent=2))
    except ImportError as exc:
        cli.error(f"Missing module: {exc.name}")
    except (OSError, ValueError, KeyError) as exc:
        cli.error(str(exc))


if __name__ == "__main__":
    main()
