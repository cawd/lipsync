"""Compare raw first beams on 650 silent clips and one clip per 82 other speakers.

Use --model for a new or resumed replay. Report-only mode accepts only complete
batches from a stamped replay. Each 95% interval covers one comparison and is
conditional on this test set. SoniSpeech sessions belong to one speaker, and
some TaL prompts recur across speakers.
"""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
import os
from pathlib import Path
import random
import re
import shutil
from tempfile import TemporaryDirectory

if __package__:
    from .replay_tuned import decode, stage
else:
    from replay_tuned import decode, stage
from cleanup import words
from eval5k import APP, WORK, digest, freeze, restore
from paired_uncertainty import cluster, interval, UNITS
from progress import save
from train import word_errors

COUNTS = {"tal": 82, "soni": 650}
BATCH = 50


def select(group):
    examples = [x for x in json.loads((WORK / "selection.json").read_bytes())["inputs"]
                if x["group"] == group]
    if group == "tal":
        # Choose by input digest only, before looking at scores or labels.
        picked = {}
        for row in sorted(examples, key=lambda r: r["sha256"]):
            picked.setdefault(cluster(group, row["id"]), row)
        examples = list(picked.values())
    if len(examples) != COUNTS[group]:
        raise ValueError("Unexpected test set")
    return examples


def references(group, examples):
    rows = json.loads((WORK / "inputs" / group / "manifest.json").read_bytes())
    refs = {r["id"]: r["reference"] for r in rows}
    if len(refs) != len(rows) or (group == "soni" and len(refs) != len(examples)):
        raise ValueError("Unexpected or duplicate manifest IDs")
    for item in examples:
        text = refs.get(item["id"])
        if (not isinstance(text, str) or hashlib.sha256(text.encode()).hexdigest() != item["label"]
                or item["words"] <= 0 or len(words(text)) != item["words"]):
            raise ValueError("Reference identity or word count mismatch")
    return refs


def unique_object(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("Duplicate checkpoint key")
    return obj


def check_stamp(dest, model=None, *, resume=False):
    stamp = dest / "model.json"
    if not (WORK / "frozen.json").is_file():
        raise ValueError("Run the paired benchmark before testing a candidate")
    if stamp.is_file():
        info = json.loads(stamp.read_bytes(), object_pairs_hook=unique_object)
        if (not isinstance(info, dict) or not isinstance(info.get("model"), str)
                or not re.fullmatch(r"[0-9a-f]{64}", info["model"])):
            raise ValueError("Invalid model stamp")
    elif not resume or model is None or any(dest.glob("*.json")):
        raise ValueError("Missing model stamp")
    else:
        info = None
    expected = dict(model=digest(model) if model is not None else info["model"],
                    app=freeze(), selection=digest(WORK / "selection.json"))
    if info is not None and info != expected:
        raise ValueError("Use a fresh output folder for a different build, model or selection")
    if info is None:
        save(stamp, json.dumps(expected))
    return expected


def checkpoints(dest, *, resume=False):
    """Reject truncated, stale or cross-batch results before skipping any work."""
    batches, results, seen = {}, {}, set()
    for group in COUNTS:
        examples = select(group)
        refs = references(group, examples)
        for start in range(0, len(examples), BATCH):
            batch = examples[start:start + BATCH]
            path = dest / f"{group}-{start:04d}.json"
            hashes = {r["sha256"] for r in batch}
            if len(hashes) != len(batch) or seen.intersection(hashes):
                raise ValueError("Duplicate locked recording")
            seen.update(hashes)
            batches[path] = (group, start, batch, refs)
            if resume and not path.exists():
                continue
            if not path.is_file():
                raise ValueError("Missing score batch")
            scores = json.loads(path.read_bytes(), object_pairs_hook=unique_object)
            if (not isinstance(scores, dict) or scores.keys() != hashes or
                    any(type(v) is not int or v < 0 for v in scores.values())):
                raise ValueError("Incorrect batch IDs or error counts")
            results[path] = scores
    extra = set(dest.glob("*.json")) - batches.keys() - {dest / "model.json", dest / "report.json"}
    if extra:
        raise ValueError("Unexpected score file")
    return batches, results


def evaluate(model, dest):
    dest.mkdir(exist_ok=True, parents=True, mode=0o700)
    info = check_stamp(dest, model, resume=True)
    batches, done = checkpoints(dest, resume=True)
    if len(batches) == len(done):
        return
    with TemporaryDirectory() as temp:
        executable, actual = stage(model, Path(temp), app=APP.parents[2])
        if actual != info["model"]:
            raise ValueError("Staged model changed")
        for out, (group, start, batch, refs) in batches.items():
            if out in done:
                continue
            with TemporaryDirectory() as tmp:
                data = Path(tmp)
                labels = []
                for i, item in enumerate(batch):
                    path = data / f"{i}.gray"
                    shutil.copyfile(WORK / "inputs" / group / (item["id"] + ".gray"), path)
                    if digest(path) != item["sha256"]:
                        raise ValueError("Video identity mismatch")
                    labels.append(dict(id=str(i), reference="hidden"))
                save(data / "manifest.json", json.dumps(labels))
                lines = decode(executable, data, len(batch))
                scores = {r["sha256"]: word_errors(refs[r["id"]], line[2] if len(line) > 2 else "")
                          for r, line in zip(batch, lines, strict=True)}
                save(out, json.dumps(scores))
                print(group, start + len(scores), sum(scores.values()), "batch errors", flush=True)


def uncertainty(group, pairs, replicates=4000, seed=42):
    """Resample paired raw error differences and word counts together."""
    blocks = defaultdict(lambda: [0, 0])
    for key, count, delta in pairs:
        block = blocks[cluster(group, key)]
        block[0] += count
        block[1] += delta
    units = list(blocks.values())
    rng = random.Random(seed)
    draws = []
    if len(units) > 1:
        for _ in range(replicates):
            count = delta = 0
            for n, d in rng.choices(units, k=len(units)):
                count += n
                delta += d
            draws.append(100 * delta / count)
    change = sum(d for _, d in units)
    return dict(metric="raw WER, trial minus stock in percentage points", unit=UNITS[group],
                clusters=len(units), method="paired cluster percentile bootstrap",
                seed=seed, replicates=replicates, deltaErrors=change,
                deltaPP=round(100 * change / sum(n for n, _ in units), 4),
                ci95PP=interval(draws) if draws else None)


def report(dest, model=None):
    check_stamp(dest, model)
    batches, scores = checkpoints(dest)
    stock = {r["hash"]: r for r in restore()}
    totals = {g: Counter() for g in COUNTS}
    pairs = defaultdict(list)
    for path, (group, _, batch, refs) in batches.items():
        for item in batch:
            h, key, count = item["sha256"], item["id"], item["words"]
            row = stock.get(h)
            if not row or (row["group"], row["id"], row["words"]) != (group, key, count):
                raise ValueError("Missing or mismatched stock comparison")
            a, b = row["base"]["errors"], scores[path][h]
            beams = row["base"]["beams"]
            if a != word_errors(refs[key], beams[0] if beams else ""):
                raise ValueError("Stock raw error count mismatch")
            totals[group].update(clips=1, words=count, stock=a, trial=b, stockExact=int(a == 0),
                                 trialExact=int(b == 0), improved=int(b < a), hurt=int(b > a))
            pairs[group].append((key, count, b - a))
    metrics = {g: dict(totals[g], uncertainty=uncertainty(g, pairs[g])) for g in COUNTS}
    save(dest / "report.json", json.dumps(metrics))
    print(json.dumps(metrics))
    return metrics


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", type=Path)
    p.add_argument("output", type=Path)
    args = p.parse_args()
    os.umask(0o077)
    if args.model:
        evaluate(args.model, args.output)
    report(args.output, args.model)
