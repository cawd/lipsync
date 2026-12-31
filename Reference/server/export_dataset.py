"""Export explicit native Mac learning data to a fresh local folder. Never uploads anything."""

import argparse
import hashlib
import json
import os
import sqlite3
import unicodedata
from collections import Counter, defaultdict
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory

from corrections import feedback_columns
from samples import FRAME_BYTES, SAMPLE_COUNT, validate_frames

DEFAULT_SOURCE = Path.home() / "Library/Application Support/LipSync/Learning/parker"
FPS = 25


def phrase_key(text):
    # Group case, punctuation, spacing and accent variants. Retain non-Latin letters.
    return "".join(c for c in unicodedata.normalize("NFKD", text.casefold()) if c.isalnum())


def clips(source):
    for i in range(SAMPLE_COUNT):
        path = source / f"{i:02}.clip"
        if path.is_file():
            phrase, clip = path.read_bytes().split(b"\n", 1)
            yield {"kind": "calibration", "phrase": phrase.decode(), "slot": i}, clip

    path = source / "corrections.sqlite3"
    if not path.is_file():
        return
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("BEGIN")
        columns = feedback_columns(db)
        if not columns:
            return
        optional = [name if name in columns else "NULL"
                    for name in ("kind", "created_at", "session_id", "mode", "original")]
        fields = ", ".join(optional)
        query = f"SELECT phrase, frames, {fields} FROM feedback WHERE frames IS NOT NULL ORDER BY rowid"
        for phrase, clip, kind, created, session, mode, original in db.execute(query):
            yield {"kind": kind or "corrected", "phrase": phrase, "createdAt": created,
                   "sessionID": session, "mode": mode, "original": original}, clip


def assign_splits(rows, seed):
    """Keep transitive session/phrase groups together. Protect the six promotion prompts."""
    prompts = json.loads(Path(__file__).with_name("prompts.json").read_text())
    reserved = {phrase_key(p) for p in prompts[3::4]}
    parent = {key: key for key in rows}

    def find(key):
        while parent[key] != key:
            parent[key] = parent[parent[key]]
            key = parent[key]
        return key

    def labels(key):
        yield rows[key]
        yield from rows[key].get("otherLabels", [])

    representatives = {}
    for key, row in rows.items():
        for label in labels(key):
            tags = [("phrase", phrase_key(label["phrase"]))]
            if label.get("sessionID"):
                tags.append(("session", label["sessionID"].lower()))
            for tag in tags:
                parent[find(key)] = find(representatives.setdefault(tag, key))

    groups = defaultdict(list)
    for key in rows:
        groups[find(key)].append(key)
    eligible = []
    for group in groups.values():
        if any(label.get("slot", 0) % 4 == 3 or phrase_key(label["phrase"]) in reserved
               for k in group for label in labels(k)):
            split = "validation"
        elif any(not rows[k].get("sessionID") for k in group):
            # Older captures have no session identity. Never report them as unseen tests.
            split = "train"
        else:
            eligible.append(group)
            continue
        for key in group:
            rows[key]["split"] = split

    # Assign entire connected components, never individual rows. Small archives
    # may have no independent test group. Do not split a component to force one.
    def order(group):
        return hashlib.sha256(f"{seed}:{min(group)}".encode()).digest()

    n = len(eligible)
    test_count = max(1, round(n * 0.1)) if n >= 2 else 0
    validation_count = max(1, round(n * 0.1)) if n >= 3 else 0
    for i, group in enumerate(sorted(eligible, key=order)):
        split = "test" if i < test_count else "validation" if i < test_count + validation_count else "train"
        for key in group:
            rows[key]["split"] = split


def export(source, destination, seed=42):
    """Stream one video at a time. Publish a complete snapshot without replacing any folder."""
    source = source.expanduser().resolve()
    destination = destination.expanduser().absolute()
    if not source.is_dir():
        raise ValueError("The native learning folder is missing.")
    if destination.exists() or destination.is_symlink():
        raise FileExistsError("Choose a new, unused destination folder.")
    if destination.resolve().is_relative_to(source):
        raise ValueError("Export outside the source folder.")
    destination.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with TemporaryDirectory(dir=destination.parent) as staging:
        root = Path(staging)
        (root / "clips").mkdir(mode=0o700)
        rows = {}
        for record, clip in clips(source):
            validate_frames(clip)
            digest = hashlib.sha256(clip).hexdigest()
            count = len(clip) // FRAME_BYTES
            if digest in rows:
                # Preserve every label and split constraint, but write the video once.
                rows[digest].setdefault("otherLabels", []).append(record)
                continue
            name = f"clips/{digest}.gray"
            with (root / name).open("xb") as file:
                os.fchmod(file.fileno(), 0o600)
                file.write(clip)
            rows[digest] = dict(record, path=name, sha256=digest, frameCount=count,
                                durationSeconds=count / FPS)
        if not rows:
            raise ValueError("No labeled video clips are available.")
        assign_splits(rows, seed)
        with (root / "manifest.jsonl").open("x", encoding="utf-8") as output:
            os.fchmod(output.fileno(), 0o600)
            for key in sorted(rows):
                output.write(json.dumps(rows[key], ensure_ascii=False, sort_keys=True) + "\n")
        summary = {"version": 1, "seed": seed, "fps": FPS, "format": "gray8", "width": 88, "height": 88,
                   "clips": len(rows), "durationSeconds": sum(r["frameCount"] for r in rows.values()) / FPS,
                   "kinds": dict(Counter(r["kind"] for r in rows.values())),
                   "splits": dict(Counter(r["split"] for r in rows.values()))}
        with (root / "dataset.json").open("x", encoding="utf-8") as output:
            os.fchmod(output.fileno(), 0o600)
            output.write(json.dumps(summary, indent=2, sort_keys=True) + "\n")
        root.rename(destination)
    return summary


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="New private directory outside the source.")
    parser.add_argument("--source", type=Path, default=DEFAULT_SOURCE, help="Native speaker directory.")
    parser.add_argument("--seed", type=int, default=42)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        print(json.dumps(export(args.source, args.destination, args.seed), sort_keys=True))
    except (ValueError, OSError, sqlite3.Error) as exc:
        parser.exit(1, f"Export failed. {exc}\n")
