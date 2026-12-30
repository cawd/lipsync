"""Fixed fifth-pass comparison on the frozen 97-clip public TaL dev split.

From /work containing base.pth, prior.pt, dev/ and the trial directories:
  python -Bu prime/paired_report.py --public-data-only --output paired-report.json
Add --selfview for a clean-silent consistency control. Nothing is installed.
Negative delta_pp means lower WER for the named candidate. Intervals resample
whole speakers jointly, retaining the word weighting of each resampled corpus.
"""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import random
import re
from types import SimpleNamespace

import torch

if __package__:
    from . import attention_eval as beam
    from .pooled_study import BASE, PUBLIC_PRIOR, SPLIT
    from .speaker_split import speaker
else:
    import attention_eval as beam
    from pooled_study import BASE, PUBLIC_PRIOR, SPLIT
    from speaker_split import speaker

BATCH = WIDTH = 6
DRAWS = 10000
SEED = 42
TRAIN = "56477326ab3d7ebcc8f02e52d70b6cd1ff51d8b652b988b5b8804ebbf83304a3"


def edits(reference, prediction):
    """Levenshtein cost with deterministic diagonal, deletion, insertion tie order."""
    target = beam.ev.words(prediction)
    # Each cell carries accumulated substitutions, deletions and insertions.
    row = [(0, 0, j) for j in range(len(target)+1)]
    for i, expected in enumerate(beam.ev.words(reference), 1):
        old, row = row, [(0, i, 0)]
        for j, actual in enumerate(target, 1):
            if actual == expected:
                row.append(old[j-1])
                continue
            s, d, a = old[j-1]
            diagonal = (s+1, d, a)
            s, d, a = old[j]
            deletion = (s, d+1, a)
            s, d, a = row[-1]
            row.append(min(diagonal, deletion, (s, d, a+1), key=sum))
    return row[-1]


def metrics(refs, hypotheses):
    total = Counter()
    per_clip = []
    for ref, paths in zip(refs, hypotheses, strict=True):
        n = len(beam.ev.words(ref))
        if not n or not 1 <= len(paths) <= 3:
            raise ValueError("Expected a scored reference with one to three beams")
        sub, delete, insert = edits(ref, paths[0])
        costs = [beam.ev.word_errors(ref, text) for text in paths]
        if sum((sub, delete, insert)) != costs[0]:
            raise ValueError("Edit counts disagree with the standard scoring rule")
        total.update(dict(clips=1, words=n, substitutions=sub, deletions=delete,
                          insertions=insert, exact=int(costs[0] == 0), errors=costs[0],
                          best3=min(costs), exact_best3=int(min(costs) == 0)))
        per_clip.append(costs[0])
    if not per_clip:
        raise ValueError("No observations")
    return dict(**total, wer=total["errors"]/total["words"]), per_clip


def compare(groups, counts, previous, candidate, draws=DRAWS):
    blocks = {}
    improved = hurt = 0
    for group, words, before, after in zip(groups, counts, previous, candidate, strict=True):
        if words <= 0 or min(before, after) < 0:
            raise ValueError("Invalid paired counts")
        cluster = blocks.setdefault(group, [0, 0])
        cluster[0] += words
        cluster[1] += after - before
        improved += int(after < before)
        hurt += int(before < after)
    if len(blocks) < 2 or draws < 2:
        raise ValueError("Need multiple speakers and resamples")
    units = [blocks[key] for key in sorted(blocks)]
    rng = random.Random(SEED)
    samples = []
    for _ in range(draws):
        sample = rng.choices(units, k=len(units))
        samples.append(100 * sum(d for _, d in sample) / sum(n for n, _ in sample))
    samples.sort()

    def percentile(q):
        pos = q * (draws - 1)
        lo = int(pos)
        return round(samples[lo] + (samples[lo+1] - samples[lo]) * (pos-lo), 4)

    delta = sum(candidate) - sum(previous)
    return dict(delta_errors=delta, delta_pp=round(100 * delta / sum(counts), 4),
                ci95_pp=[percentile(.025), percentile(.975)], improved=improved, hurt=hurt,
                tied=len(counts)-improved-hurt, speakers_improved=sum(d < 0 for _, d in units),
                speakers_hurt=sum(d > 0 for _, d in units))


def summarize(groups, refs, arms):
    counts = [len(beam.ev.words(ref)) for ref in refs]
    pairs = [("continue", "prior"), ("paired", "prior"), ("paired", "continue")]
    if "selfview" in arms:
        pairs += [("selfview", "prior"), ("selfview", "continue"), ("paired", "selfview")]
    comparisons = {f"{a}_vs_{b}": compare(groups, counts, arms[b], arms[a]) for a, b in pairs}
    # An improvement on dev permits wider testing only. It does not promote weights.
    return dict(comparisons=comparisons, speakers=len(set(groups)), bootstrap_draws=DRAWS,
                seed=SEED, paired_beats_both=all(comparisons[f"paired_vs_{key}"]["delta_errors"] < 0
                                                 for key in ("prior", "continue")))


def verify_packet(packet, name):
    required = dict(complete=True, base_sha256=BASE, layers=list(range(12)), train_projection=True)
    if name != "prior":
        required.update(epoch=5, initial_sha256=PUBLIC_PRIOR, batch_size=BATCH, processed=555,
                        clips=555, lr=.000004, seed=42, shift=True, augment=True, dataset_sha256=TRAIN)
    if name in ("paired", "selfview"):
        required.update(teacher=name, kl_weight=.1)
        key = packet.get("teacher_sha256", "")
        if (not re.fullmatch(r"[0-9a-f]{64}", key) or key == SPLIT
                or not 0 < packet.get("kept_tokens", 0) <= packet.get("train_tokens", 0)
                or not 0 < packet.get("pairs", 0) <= 555
                or (name == "selfview") != (key == TRAIN)
                or (name == "selfview" and packet["pairs"] != 555)):
            raise ValueError("Invalid teacher coverage or source")
    elif packet.get("teacher") is not None:
        raise ValueError("Unexpected teacher in baseline checkpoint")
    if (any(packet.get(k) != value for k, value in required.items())
            or packet.get("dataset_sha256") in (None, SPLIT)
            or packet.get("tempo") or packet.get("mix_style") or packet.get("word_risk")):
        raise ValueError(f"Incompatible checkpoint for {name}")


def digest(path):
    if not path.is_file() or path.is_symlink():
        raise ValueError("Missing or linked checkpoint")
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def aligned_rows(folder, batches, fingerprint):
    if fingerprint != SPLIT:
        raise ValueError("Expected the frozen TaL dev split")
    # cache_data uses a stable sort by frame count. Match its order including ties.
    rows = json.loads((folder / "manifest.json").read_bytes())
    for row in rows:
        speaker(row["id"])
    rows.sort(key=lambda r: (folder / (r["id"] + ".gray")).stat().st_size)
    groups = [speaker(row["id"]) for row in rows]
    refs = [ref for _, labels in batches for ref in labels]
    if (len(rows) != 97 or len(set(groups)) != 12 or sum(len(beam.ev.words(r)) for r in refs) != 761
            or refs != [row["reference"] for row in rows]):
        raise ValueError("Unexpected development cohort or alignment")
    return groups, refs


@torch.inference_mode()
def run(selfview):
    base, folder = Path("base.pth"), Path("dev")
    if (folder.is_symlink() or digest(base) != BASE or digest(Path("prior.pt")) != PUBLIC_PRIOR):
        raise ValueError("Expected frozen public starting weights and local dev directory")
    torch.set_num_threads(2)
    os.environ["LIPSYNC_MODEL"] = str(beam.ev.ft.public_path(base))
    from avsr import Recognizer

    model = Recognizer(training=True)
    model.video.to("cuda")
    args = SimpleNamespace(data=folder, batch_size=BATCH, device="cuda", limit=None)
    batches, fingerprint = beam.ev.cache_data(args, model)
    groups, refs = aligned_rows(folder, batches, fingerprint)
    expected = beam.ev.ft.configure(model.video, SimpleNamespace(layers=list(range(12)), train_projection=True))
    models, arms = {}, {}
    names = ["prior", "continue", "paired"] + (["selfview"] if selfview else [])
    for name in names:
        path = Path("prior.pt") if name == "prior" else Path(name) / "epoch-005.pt"
        if path.parent.is_symlink():
            raise ValueError("Linked model directory")
        sha = PUBLIC_PRIOR if name == "prior" else digest(path)
        packet = torch.load(path, map_location="cpu", weights_only=True)
        verify_packet(packet, name)
        if set(packet["weights"]) != set(expected):
            raise ValueError("Incomplete encoder or unexpected parameters")
        model.video.load_state_dict(packet["weights"], strict=False)
        epoch = packet["epoch"]
        coverage = {k: packet[k] for k in ("pairs", "kept_tokens", "train_tokens", "kl_weight", "teacher_sha256")
                    if k in packet}
        del packet
        results = beam.predict(model, batches, WIDTH)
        scores, arms[name] = metrics(refs, results)
        models[name] = dict(**scores, epoch=epoch, sha256=sha, **coverage)
        print(json.dumps(dict(arm=name, **models[name])), flush=True)
    return dict(dataset_sha256=fingerprint, decoder="attention_ctc", beam=WIDTH, batch_size=BATCH,
                models=models, **summarize(groups, refs, arms))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", action="store_true", required=True)
    parser.add_argument("--output", type=Path, default=Path("paired-report.json"))
    parser.add_argument("--selfview", action="store_true")
    options = parser.parse_args()
    if options.output.exists():
        parser.error("Choose a new report filename")
    os.umask(0o077)
    report = run(options.selfview)
    with options.output.open("x") as out:
        json.dump(report, out, indent=2)
    print(json.dumps(report), flush=True)
