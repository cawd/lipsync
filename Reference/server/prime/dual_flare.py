"""Paired public FLARE Large test at beam six on synchronized 25 Hz crops.

From /work on a PyTorch CUDA worker:
  python -Bu prime/dual_flare.py --public-data-only --data duo --fetch \
      --sha256 "$DIGEST" --clips "$N" --words "$W"

Pin the entire manifest before running. In manifest order, feed SHA256(mouth),
SHA256(face), SHA256(reference UTF-8) binary digests to an outer SHA256. An
untracked row has missing=true and two absent files, each hashed as b"".
Both conditions score every row. No transcripts or filenames leave the worker.
This measures the face contribution within the local port. Numerical parity
with the complete upstream Fairseq implementation has not been established.
"""
import argparse
from collections import Counter
from dataclasses import dataclass
import hashlib
import json
import math
import os
from pathlib import Path
import re
import statistics
import time
from urllib.request import urlopen

import torch

if __package__:
    from .evaluate import ft, word_errors, words
else:
    from evaluate import ft, word_errors, words
from flare_eval import Flare, RELEASES, REV


BEAM = 6
LARGE_BYTES = 4847720701
FOLDER, CHECKSUM = RELEASES["large"]
URL = (f"https://huggingface.co/Anony94/FLARE-checkpoints/resolve/{REV}/"
       f"{FOLDER}/finetuned/checkpoints/checkpoint_last.pt")


@dataclass(frozen=True)
class Pair:
    mouth: bytes
    face: bytes
    reference: str


def log(event, **record):
    print(json.dumps(dict(event=event, **record), allow_nan=False), flush=True)


def read_cohort(root, sha256, clips, word_count):
    """Retain verified bytes so neither arm can read a changed file."""
    root = ft.public_path(root)
    manifest = root / "manifest.json"
    if manifest.is_symlink() or not manifest.is_file():
        raise ValueError("Expected a regular public manifest")
    rows = json.loads(manifest.read_bytes())
    if not isinstance(rows, list) or not rows or len(rows) != clips:
        raise ValueError("Wrong public cohort size")
    digest = hashlib.sha256()
    ids, tracked, seen = set(), set(), set()
    pairs = []
    for row in rows:
        if not isinstance(row, dict):
            raise ValueError("Invalid manifest row")
        key, ref = row.get("id"), row.get("reference")
        missing = row.get("missing", False)
        if (not isinstance(key, str) or not re.fullmatch(r"[A-Za-z0-9_.-]+", key) or key in ids
                or not isinstance(missing, bool) or not isinstance(ref, str) or not words(ref)):
            raise ValueError("Invalid or duplicate public example")
        ids.add(key)
        views = []
        for ext in (".gray", ".face"):
            path = root / (key + ext)
            if path.is_symlink() or (missing and path.exists()):
                raise ValueError("Linked or unexpected crop")
            raw = b""
            if not missing:
                if not path.is_file() or path.stat().st_size > 375 * ft.FRAME_BYTES:
                    raise ValueError("Missing or oversized crop")
                raw = path.read_bytes()
                ft.validate_frames(raw)
                tracked.add(key)
            fingerprint = hashlib.sha256(raw).digest()
            if raw and fingerprint in seen:
                raise ValueError("Duplicate crop or repeated view")
            seen.add(fingerprint)
            digest.update(fingerprint)
            views.append(raw)
        if len(views[0]) != len(views[1]):
            raise ValueError("Mismatched mouth and face frame counts")
        digest.update(hashlib.sha256(ref.encode("utf-8")).digest())
        pairs.append(Pair(*views, ref))
    if not tracked or any({p.stem for p in root.glob("*" + ext)} != tracked for ext in (".gray", ".face")):
        raise ValueError("Unexpected public crop inventory")
    if sum(len(words(p.reference)) for p in pairs) != word_count or digest.hexdigest() != sha256:
        raise ValueError("Wrong word count or cohort digest")
    return pairs


def checkpoint(path, fetch):
    if path.is_symlink():
        raise ValueError("Linked checkpoint")
    path = ft.public_path(path)
    if fetch and not path.exists():
        log("fetch", bytes=LARGE_BYTES, sha256=CHECKSUM)
        digest = hashlib.sha256()
        with urlopen(URL, timeout=120) as response, ft.atomic_writer(path) as out:
            while chunk := response.read(4 * 1024 * 1024):
                if out.tell() + len(chunk) > LARGE_BYTES:
                    raise ValueError("Oversized FLARE download")
                digest.update(chunk)
                out.write(chunk)
            if out.tell() != LARGE_BYTES or digest.hexdigest() != CHECKSUM:
                raise ValueError("Incomplete or invalid FLARE download")
    if not path.is_file() or path.stat().st_size != LARGE_BYTES:
        raise ValueError("Missing or incorrect FLARE Large checkpoint. Use --fetch for missing assets.")
    # load_release rechecks the complete digest even if the file was pre-staged.
    return path


def check_branches(weights):
    """Confirm the tied backbone and distinct projections in the pinned release."""
    lip = "feature_extractor_video_lip."
    face = "feature_extractor_video_face."
    trunk = {k[len(lip):] for k in weights if k.startswith(lip + "resnet.")}
    other = {k[len(face):] for k in weights if k.startswith(face + "resnet.")}
    if len(trunk) != 89 or other != trunk or any(not torch.equal(weights[lip + k], weights[face + k]) for k in trunk):
        raise ValueError("Expected shared FLARE visual backbone")
    if (weights["post_extract_proj.weight"].shape != (768, 2304)
            or weights["decoder.embed_tokens.weight"].shape != (1000, 768)
            or torch.equal(weights[lip + "proj.weight"], weights[face + "proj.weight"])):
        raise ValueError("Incorrect FLARE Large projections")


def measurements(counts, times):
    ordered = sorted(times)
    return dict(counts, wer=counts["errors"] / counts["words"], exact_rate=counts["exact"] / counts["clips"],
                timed=len(times), seconds=round(sum(times), 3), median_ms=round(1000 * statistics.median(times), 2),
                p95_ms=round(1000 * ordered[math.ceil(.95 * len(times)) - 1], 2))


def score(pairs, predict, synchronize):
    """Alternate the first condition. Time only synchronized calls on tracked clips."""
    totals = {"lips": Counter(), "both": Counter()}
    times = {"lips": [], "both": []}
    paired = Counter()
    for i, pair in enumerate(pairs, 1):
        predictions = {"lips": [""], "both": [""]}
        if pair.mouth:
            for arm in (("lips", "both") if i % 2 else ("both", "lips")):
                face = pair.face if arm == "both" else None
                synchronize()
                start = time.monotonic()
                paths = predict(pair.mouth, beam=BEAM, face=face)
                synchronize()
                times[arm].append(time.monotonic() - start)
                predictions[arm] = paths[:3] or [""]
        costs = {}
        for arm, paths in predictions.items():
            distances = [word_errors(pair.reference, text) for text in paths]
            costs[arm] = distances[0]
            totals[arm].update(clips=1, words=len(words(pair.reference)), errors=distances[0],
                               exact=int(distances[0] == 0), best3=min(distances),
                               exact_best3=int(min(distances) == 0), empty=int(not words(paths[0])))
        change = costs["both"] - costs["lips"]
        paired.update(improved=int(change < 0), hurt=int(change > 0), tied=int(change == 0),
                      gained_exact=int(costs["both"] == 0 < costs["lips"]),
                      lost_exact=int(costs["lips"] == 0 < costs["both"]))
        if i == 1 or i % 10 == 0:
            log("progress", clips=i)
    lips, both = totals["lips"], totals["both"]
    delta = both["errors"] - lips["errors"]
    change_exact = both["exact"] - lips["exact"]
    return dict(lips=measurements(lips, times["lips"]), both=measurements(both, times["both"]),
                paired=dict(paired, delta_errors=delta, delta_wer_pp=100 * delta / lips["words"],
                            delta_exact=change_exact, delta_exact_pp=100 * change_exact / lips["clips"]))


@torch.inference_mode()
def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--data", type=Path, required=True)
    cli.add_argument("--sha256", required=True)
    cli.add_argument("--clips", type=int, required=True)
    cli.add_argument("--words", type=int, required=True)
    cli.add_argument("--verify-only", action="store_true", help="Check the complete data without loading a model")
    cli.add_argument("--checkpoint", type=Path, default=Path("flare-large.pt"))
    cli.add_argument("--fetch", action="store_true", help="Fetch only a missing pinned FLARE checkpoint")
    args = cli.parse_args()
    os.umask(0o077)
    if not re.fullmatch("[0-9a-f]{64}", args.sha256) or min(args.clips, args.words) < 1:
        cli.error("Pin a SHA-256 digest and positive denominator counts")
    pairs = read_cohort(args.data, args.sha256, args.clips, args.words)
    summary = dict(dataset_sha256=args.sha256, clips=args.clips, words=args.words,
                   missing=sum(not p.mouth for p in pairs),
                   frames=sum(len(p.mouth) // ft.FRAME_BYTES for p in pairs))
    log("verified", **summary)
    if args.verify_only:
        return
    if not torch.cuda.is_available():
        cli.error("CUDA required for the GPU experiment")
    torch.set_num_threads(1)
    torch.backends.cuda.matmul.allow_tf32 = False
    torch.backends.cudnn.allow_tf32 = False
    model = Flare("large", checkpoint(args.checkpoint, args.fetch))
    check_branches(model.w)
    model.w = {k: v.to("cuda", dtype=torch.float32 if v.is_floating_point() else v.dtype)
               for k, v in model.w.items() if not k.startswith(("feature_extractor_video_face.resnet.",
                                                                "feature_extractor_audio."))}
    start = time.monotonic()
    with torch.device("cuda"):
        results = score(pairs, model.hypotheses, torch.cuda.synchronize)
    log("done", model="flare-large", revision=REV, sha256=CHECKSUM, beam=BEAM,
        seconds=round(time.monotonic() - start, 3), **summary, **results)


if __name__ == "__main__":
    main()
