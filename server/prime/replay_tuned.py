"""Replay public manifest.json + <id>.gray examples through an isolated Mac reader.

From server/:
    .venv/bin/python prime/replay_tuned.py --model /tmp/trial/MacReader.safetensors \
        --data /tmp/ls-soni-test --offset 0 --limit 5 --json /tmp/trial/result.json

The app receives only numbered frames and a dummy label. Scoring runs here.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

SERVER = Path(__file__).resolve().parents[1]
APP = SERVER.parent / "DerivedData/Build/Products/Release/LipSync.app"
sys.path.insert(0, str(SERVER))
from cleanup import words
from samples import validate_frames
from train import word_errors


def prepare(data, folder, offset, limit):
    if offset < 0 or (limit is not None and limit <= 0):
        raise ValueError("Expected nonnegative offset and positive limit")
    manifest = data / "manifest.json" if data.is_dir() else data
    rows = json.loads(manifest.read_bytes())
    if not isinstance(rows, list) or offset >= len(rows):
        raise ValueError("Expected a nonempty slice of the public manifest")
    refs, seen = [], set()
    folder.mkdir(mode=0o700)
    for i, row in enumerate(rows[offset:None if limit is None else offset + limit]):
        key, ref = row["id"], row["reference"]
        if (not re.fullmatch(r"[A-Za-z0-9._-]+", key) or key in seen
                or not isinstance(ref, str) or not words(ref)):
            raise ValueError(f"Invalid or duplicate example at index {i + offset}")
        source = manifest.parent / f"{key}.gray"
        if source.is_symlink() or not source.is_file():
            raise ValueError(f"Missing or linked video at index {i + offset}")
        frames = source.read_bytes()
        validate_frames(frames)
        (folder / f"{i}.gray").write_bytes(frames)
        refs.append(ref)
        seen.add(key)
    hidden = [dict(id=str(i), reference="hidden") for i in range(len(refs))]
    (folder / "manifest.json").write_text(json.dumps(hidden))
    return refs


def stage(model, root, *, app=None):
    if model.suffix != ".safetensors" or not model.is_file():
        raise ValueError("Expected a .safetensors reader")
    trial = root / "LipSync.app"
    # Independent files throughout, including the executable modified by codesign.
    shutil.copytree(app or APP, trial, copy_function=shutil.copy)
    reader = trial / "Contents/Resources/MacReader.safetensors"
    reader.unlink()
    shutil.copyfile(model, reader)
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", trial],
                   check=True, timeout=90)
    with reader.open("rb") as stream:
        model_hash = hashlib.file_digest(stream, "sha256").hexdigest()
    return trial / "Contents/MacOS/LipSync", model_hash


def decode(executable, folder, count):
    env = {k: v for k, v in os.environ.items() if not k.startswith("LIPSYNC_")}
    env.update(LIPSYNC_BENCHMARK=str(folder), LIPSYNC_PRINT_BEAMS="1")
    result = subprocess.run([executable, "--study-reader"], env=env, capture_output=True,
                            check=True, text=True, timeout=max(240, count * 12))
    lines = [json.loads(line) for line in result.stdout.splitlines() if line.startswith('["')]
    if (" missing 0 " not in result.stdout or len(lines) != count
            or any(len(row) < 2 or row[0] != str(i) or not all(isinstance(s, str) for s in row)
                   for i, row in enumerate(lines))):
        raise ValueError("Incomplete or out-of-order reader results")
    return lines


def score(refs, lines):
    total = sum(len(words(ref)) for ref in refs)
    raw, clean = [], []
    for ref, (_, text, *beams) in zip(refs, lines, strict=True):
        raw.append(word_errors(ref, beams[0] if beams else ""))
        clean.append(word_errors(ref, text))

    def metrics(errors):
        return dict(errors=sum(errors), exact=errors.count(0), wer=sum(errors) / total)

    return dict(clips=len(refs), words=total, raw=metrics(raw), clean=metrics(clean),
                improved=sum(a > b for a, b in zip(raw, clean)),
                hurt=sum(a < b for a, b in zip(raw, clean)))


def replay(model, data, offset=0, limit=None, predictions=None):
    with TemporaryDirectory(prefix="lipsync-replay-") as tmp:
        root = Path(tmp)
        refs = prepare(data, root / "inputs", offset, limit)
        executable, model_hash = stage(model, root)
        lines = decode(executable, root / "inputs", len(refs))
        if predictions is not None:
            manifest = data / "manifest.json" if data.is_dir() else data
            rows = json.loads(manifest.read_bytes())[offset:offset+len(lines)]
            values = [dict(id=item["id"], text=line[2] if len(line)>2 else "")
                      for item, line in zip(rows, lines, strict=True)]
            with predictions.open("x") as f:
                json.dump(values,f)
        return dict(model_sha256=model_hash, offset=offset, **score(refs, lines))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--offset", type=int, default=0)
    parser.add_argument("--limit", type=int)
    parser.add_argument("--predictions",type=Path,help="Optional public evaluation hypotheses")
    parser.add_argument("--json", type=Path, help="Write aggregate metrics to a fresh JSON file")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.json and (args.json.exists() or args.json.suffix != ".json" or
                          any(p.suffix.lower() == ".app" for p in args.json.resolve().parents)):
            raise ValueError("Choose a fresh .json path outside any app bundle")
        result = replay(args.model, args.data, args.offset, args.limit, args.predictions)
        report = json.dumps(result, indent=2)
        if args.json:
            args.json.parent.mkdir(parents=True, exist_ok=True)
            with args.json.open("x") as stream:
                stream.write(report + "\n")
        print(report)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
