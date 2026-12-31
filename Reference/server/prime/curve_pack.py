"""Make a reproducible public SoniSpeech dose-response study. No upload."""
import argparse
from collections import defaultdict
import hashlib
import io
import json
import os
from pathlib import Path
import re
import tarfile


def select(folder, prefix, people, clips):
    groups = defaultdict(list)
    for row in json.loads((folder / "manifest.json").read_bytes()):
        if set(row) != {"id", "reference"} or not re.fullmatch(prefix + "_[0-9]+", row["id"]):
            raise ValueError("Unexpected public example")
        groups[int(row["id"].split("_")[1]) // 50].append(row)
    if len(groups) < people or any(len(group) != 50 for group in groups.values()):
        raise ValueError("Expected complete sessions")
    ordered = [sorted(groups[s], key=lambda r: hashlib.sha256(("curve-v1/" + r["id"]).encode()).digest())
               for s in sorted(groups)[:people]]
    return [g[i] for i in range(clips) for g in ordered]


def pack(training, evaluation, output):
    labels, seen = set(), set()
    with tarfile.open(output, "x") as archive:
        def add(name, data):
            entry = tarfile.TarInfo(name)
            entry.mode, entry.size = 0o600, len(data)
            archive.addfile(entry, io.BytesIO(data))
        for split, root, rows in [
            ("fit", training, select(training, "train", 16, 10)),
            ("check", evaluation, select(evaluation, "test", 10, 8))
        ]:
            for i, row in enumerate(rows):
                path = root / (row["id"] + ".gray")
                if path.is_symlink() or not path.is_file():
                    raise ValueError("Invalid video")
                pixels = path.read_bytes()
                digest = hashlib.sha256(pixels).digest()
                key = re.sub("[^a-z0-9]", "", row["reference"].lower())
                if not key or key in labels or digest in seen or len(pixels) % 7744 or not 5 <= len(pixels)//7744 <= 375:
                    raise ValueError("Invalid or overlapping public video or transcript")
                seen.add(digest)
                labels.add(key)
                add(f"{split}/{i}.gray", pixels)
            add(split + "/targets.json", json.dumps([row["reference"] for row in rows]).encode())
            add(split + "/SOURCE.txt", (root / "SOURCE.txt").read_bytes())


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("training", "evaluation", "output"):
        p.add_argument(name, type=Path)
    args = p.parse_args()
    os.umask(0o077)
    pack(args.training, args.evaluation, args.output)
