"""Download ordinary spoken TaL lip videos from the existing train speakers only.

On the worker install rsync, av and numpy. Copy this file and tal_scale.py
into scripts/, server/prime/speaker_split.py into server/prime/ (or prime/),
and only the public TaL manifest.json and inventory.json into silent/. Run

    python scripts/tal_auxiliary.py silent cache auxiliary --exclude soni/manifest.json

The official text prompts label these *voiced* clips. Do not count them as
silent examples. The cache is resumable. The output directory must be new.
"""
import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from itertools import zip_longest
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "server/prime"), str(ROOT / "prime"), str(ROOT / "scripts")]
from speaker_split import normalized, partitions, speaker

SOURCE = "rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/"
# Bind the exclusions to the full published silent inventory used by this study.
SILENT = {
    "manifest.json": "ec0f257edd6e4576dda61f8fe219094fb3440b2bbf236724897394c9c4056e25",
    "inventory.json": "e8ee7f06c4451ce01c0b9718b47fa680c384b19e0c377adb0d617597602eac4d",
}
TRAIN_SHA = "061ff6eeabb72e35ec671f42e01b5a15e2bb9fe730a840c80aed4b5d95b1b272"


def restrictions(silent, excludes):
    def verified(name):
        data = (silent / name).read_bytes()
        if sha256(data).hexdigest() != SILENT[name]:
            raise ValueError("Expected the original 1,508-entry public TaL inventory and 1,503-row manifest")
        return json.loads(data)

    videos = {r["id"]: r["sha256"] for r in verified("inventory.json") if "sha256" in r}
    rows = [dict(**r, sha256=videos[r["id"]]) for r in verified("manifest.json")]
    users = sorted({speaker(r["id"]) for r in partitions(rows)["train"]})
    if sha256(" ".join(users).encode()).hexdigest() != TRAIN_SHA:
        raise ValueError("Unexpected TaL training speakers")
    blocked = {normalized(r["reference"]) for r in rows}
    # Five clips exceeded the silent duration limit. Only this one was unique.
    blocked.add(normalized("His hip struck the knee of the next player."))
    seen = set(videos.values())
    for manifest in excludes:
        for r in json.loads(manifest.read_bytes()):
            blocked.add(normalized(r["reference"]))
            if "sha256" in r:
                seen.add(r["sha256"])
    return users, blocked, seen


def folders(users):
    return {"TaL80": [u for u in users if u != "TaL1"],
            "TaL1": ["day1_no_vid_sync"] + [f"day{i}" for i in range(2, 7)] if "TaL1" in users else []}


def sync(cache, users, videos=None):
    """Fetch prompt metadata first, then only the exact selected video paths."""
    for dataset, sessions in folders(users).items():
        if not sessions:
            continue
        dest = cache / dataset
        dest.mkdir(parents=True, exist_ok=True)
        cmd = ["rsync", "-rt", "--timeout=180", "--chmod=Du+rwx,Fu+rw"]
        contents = None
        if videos is None:
            cmd += ["--include=/" + name + "/" for name in sessions]
            cmd += ["--include=*_aud.txt", "--exclude=*"]
        else:
            paths = sorted(p.relative_to(dest).as_posix() for p in videos if p.is_relative_to(dest))
            if not paths:
                continue
            cmd.append("--files-from=-")
            contents = "\n".join(paths) + "\n"
        subprocess.run([*cmd, SOURCE + dataset + "/core/", str(dest) + "/"],
                       check=True, input=contents, text=True)


def select(cache, users, blocked):
    """Interleave speakers, treating the six TaL1 sessions as a single speaker."""
    grouped = defaultdict(list)
    for dataset, sessions in folders(users).items():
        for session in sessions:
            folder = cache / dataset / session
            if folder.is_symlink() or folder.parent.is_symlink():
                raise ValueError("Linked source folder")
            user = session if dataset == "TaL80" else "TaL1"
            for path in sorted(folder.glob("*_aud.txt")):
                if path.is_symlink() or not re.fullmatch(r"[0-9]+_aud\.txt", path.name):
                    continue
                lines = path.read_text(encoding="utf-8-sig").splitlines()
                text = lines[0].strip() if lines else ""
                if not any(c.isalpha() for c in text) or normalized(text) in blocked:
                    continue
                key = f"{dataset}_{session}_{path.stem}"
                grouped[user].append((key, text, path.with_suffix(".mp4")))
    if set(grouped) != set(users):
        raise ValueError("Missing usable prompts for one or more training speakers")
    def order(value):
        return sha256(("tal-aux-v1/" + value).encode()).digest()
    groups = [sorted(grouped[u], key=lambda r: order(r[0])) for u in sorted(users, key=order)]
    used = set(blocked)
    for group in zip_longest(*groups):
        for row in group:
            if row and normalized(row[1]) not in used:
                used.add(normalized(row[1]))
                yield row


def prepare(cache, out, users, blocked, seen, limit, workers, offline, previous=None):
    from tal_scale import encode, CREDIT
    if not offline:
        sync(cache, users)
    candidates = list(select(cache, users, blocked))
    if previous:
        # Subtract only after reconstructing the speaker-balanced selection.
        # Some speakers run out of unique prompts in the first tranche.
        rows = json.loads((previous / "manifest.json").read_text())
        if len(rows) != 5000 or rows != [dict(id=k, reference=t) for k, t, _ in candidates[:5000]]:
            raise ValueError("Unexpected first 5000 voiced clips")
        for row in rows:
            seen.add(sha256((previous / (row["id"]+".gray")).read_bytes()).hexdigest())
        candidates = candidates[len(rows):]
    print(f"{len(candidates)} disjoint voiced prompts across {len(users)} speakers", flush=True)
    out.mkdir(mode=0o700)
    rows, audit = [], []
    counts = Counter()
    with ThreadPoolExecutor(max_workers=workers) as pool:
        offset = 0
        while len(rows) < limit and offset < len(candidates):
            batch = candidates[offset:offset+min(512, limit-len(rows))]
            offset += len(batch)
            paths = [r[2] for r in batch]
            if any(path.is_symlink() for path in paths):
                raise ValueError("Linked input video")
            if not offline:
                sync(cache, users, paths)
            # Bound pending frame buffers when one video takes longer to decode.
            for i in range(0, len(batch), workers*2):
                chunk = batch[i:i+workers*2]
                decoded = pool.map(encode, (r[2] for r in chunk))
                for (key, text, path), (label, pixels, issue) in zip(chunk, decoded, strict=True):
                    record = dict(id=key, source=str(path.relative_to(cache)), mode="voiced")
                    audit.append(record)
                    if issue:
                        record["excluded"] = issue
                        continue
                    if label != text:
                        raise ValueError("Prompt changed during video transfer")
                    digest = sha256(pixels).hexdigest()
                    if digest in seen:
                        record["excluded"] = "Duplicate recording"
                        continue
                    seen.add(digest)
                    counts["TaL1" if key.startswith("TaL1_") else key.split("_")[1]] += 1
                    record.update(sha256=digest, frames=len(pixels)//7744)
                    (out / (key + ".gray")).write_bytes(pixels)
                    rows.append(dict(id=key, reference=text))
            print("Accepted", len(rows), "of", offset, "voiced clips", flush=True)
    if not rows or (not previous and limit >= len(users) and set(counts) != set(users)):
        raise ValueError("Incomplete speaker coverage")
    (out / "SOURCE.txt").write_text(CREDIT.split("Derived only")[0] + SOURCE +
        "\nDerived from core ordinary voiced *_aud.mp4 lip video and first-line prompts. "
        "25 fps nearest timestamp, 88x66 grayscale with 11 edge rows above and below. "
        "Training only. No audio or ultrasound.\n")
    (out / "inventory.json").write_text(json.dumps(audit))
    (out / "by_speaker.json").write_text(json.dumps(counts, sort_keys=True))
    tmp = out / "manifest.tmp"
    tmp.write_text(json.dumps(rows))
    tmp.replace(out / "manifest.json")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("silent", "cache", "out"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--exclude", type=Path, action="append", default=[])
    parser.add_argument("--limit", type=int, default=5000)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--previous", type=Path, help="Continue after the verified 5000-clip first tranche")
    args = parser.parse_args()
    if not 1 <= args.limit <= 5000 or not 1 <= args.workers <= 16:
        parser.error("Use 1–5000 clips and 1–16 workers")
    prepare(args.cache, args.out, *restrictions(args.silent, args.exclude),
            args.limit, args.workers, args.offline, args.previous)
