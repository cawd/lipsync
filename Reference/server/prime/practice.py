"""Local packaging and single-use Mac evaluation of opt-in silent practice.

Prepare only the labeled training subset, encrypted for a disposable worker.
This module does not contact Prime. For evaluation, hypotheses are computed
from numbered frames before scoring. Neither hints nor cleanup are enabled.
"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import random
import re
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER))
from cleanup import words
from samples import validate_frames
from train import word_errors

HOME = Path.home() / "Library/Application Support/LipSync"
SCHEDULE = SERVER.parent / "LipSyncMac/PracticePrompts.txt"
RESEARCH_SHA = "ed02f9e458031c8eb9051df66d9d7b6a8494b2c101b9a2aa8d7023818f1c8c76"
TAL_SHA = "f838b06eb4db0c507729111628f88adf3b59578129add2bfe4b0631e7dda4b1a"


POOLED_SHA = "26f08f49900e0b7ed4ea247e6876a7fdcdb53ce2eaa5d6893c1e4dfc29db96ce"
POOLED_READER_SHA = "e4dc26e684a447be8008a3d849fa3e0669daf20630945565f923925a72bf1797"


def read_rows(home=HOME, *, evaluation=False, quick=False):
    blocks = [s.splitlines() for s in SCHEDULE.read_text().strip().split("\n\n")]
    if list(map(len, blocks)) != [71, 71, 40, 40]:
        raise ValueError("Wrong prompt schedule")
    train, check = [], []
    for i in range(24):
        data = (home / f"Learning/parker/{i:02}.clip").read_bytes()
        label, pixels = data.split(b"\n", 1)
        validate_frames(pixels)
        if i % 4 != 3:
            train.append((label.decode(), pixels))
        elif quick and evaluation:
            check.append((label.decode(), pixels))
    labels = [re.sub("[^a-z0-9]", "", t.lower()) for t in
              [p for p, _ in train] + [p for block in blocks for p in block]]
    if len(set(labels)) != 240:
        raise ValueError("Duplicate training or evaluation prompt")
    for n, prompts in enumerate(blocks, 1):
        if quick and n > 1 or n > 2 and not evaluation:
            break
        split = "train" if n <= 2 else "evaluation"
        for i, phrase in enumerate(prompts):
            if quick and i >= (16 if evaluation else 10):
                break
            folder = home / f"Practice-v1/session-{n}/take-{i}"
            if not folder.is_dir() or folder.is_symlink():
                raise ValueError(f"Session {n} needs take {i+1}")
            meta = json.loads((folder / "metadata.json").read_bytes())
            expected = dict(accepted=True, mode="silent", split=split, session=n, index=i, phrase=phrase)
            if any(meta.get(k) != v for k, v in expected.items()):
                raise ValueError("Recording does not match its assigned prompt and split")
            frames = (folder / "native.gray").read_bytes()
            validate_frames(frames)
            if len(frames) < 20 * 7744 or len(meta["observations"]) * 16384 != (folder / "wide.gray").stat().st_size:
                raise ValueError("Incomplete practice take")
            (train if n <= 2 and (not quick or i < 10) else check).append((phrase, frames))
    if len({hashlib.sha256(f).digest() for _, f in train+check}) != len(train)+len(check):
        raise ValueError("Repeated video")
    return train, check


def identity(rows):
    return hashlib.sha256(b"".join(hashlib.sha256(t.encode()).digest() + hashlib.sha256(f).digest()
                                   for t, f in rows)).hexdigest()


def package(rows, *, quick=False):
    if len(rows) != (28 if quick else 160):
        raise ValueError("Incomplete training subset")
    return package_training(rows)


def package_training(rows):
    """Serialize only a caller-validated fitting cohort, immediately before encryption."""
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w") as archive:
        def write(path, data):
            member = tarfile.TarInfo("fit/" + path)
            member.mode, member.size = 0o600, len(data)
            archive.addfile(member, io.BytesIO(data))
        for i, (_, frames) in enumerate(rows):
            write(f"{i}.gray", frames)
        write("targets.json", json.dumps([t for t, _ in rows]).encode())
        write("identity", identity(rows).encode())
    return buffer.getvalue()


def compare(refs, readings):
    if len(refs) != 80 or any(len(v) != 80 for v in readings.values()):
        raise ValueError("Expected two complete 40-phrase sessions")
    counts = [len(words(text)) for text in refs]
    errors = {k: [word_errors(t, p) for t, p in zip(refs, lines, strict=True)]
              for k, lines in readings.items()}
    totals = {k: dict(errors=sum(v), exact=v.count(0), sessions=[sum(v[:40]), sum(v[40:])])
              for k, v in errors.items()}
    best = min(("stock", "personal", "research"), key=lambda k: totals[k]["errors"])
    changes = [x-y for x, y in zip(errors[best], errors["candidate"], strict=True)]
    rng = random.Random(42)
    sampled = []
    for _ in range(5000):
        ids = rng.choices(range(40), k=40) + rng.choices(range(40, 80), k=40)
        sampled.append(100 * sum(changes[i] for i in ids)/sum(counts[i] for i in ids))
    sampled.sort()
    gain = 100 * sum(changes) / sum(counts)
    both = sum(changes[:40]) > 0 and sum(changes[40:]) > 0
    return dict(words=sum(counts), models=totals, baseline=best, gainPoints=gain,
                paired95=[sampled[125], sampled[4874]], eligible=gain >= 5 and sampled[125] > 0 and both)


def quick_scores(refs, readings):
    if len(refs) != 12 or any(len(v) != 12 for v in readings.values()):
        raise ValueError("Expected six reserved calibration and six new practice clips")
    def score(start):
        labels = refs[start:start+6]
        scores = {}
        for key, lines in readings.items():
            errors = [word_errors(t, p) for t, p in zip(labels, lines[start:start+6], strict=True)]
            scores[key] = dict(errors=sum(errors), exact=errors.count(0))
        return dict(words=sum(len(words(t)) for t in labels), models=scores)
    # The small diagnostic can never switch readers automatically.
    return dict(eligible=False, calibration=score(0), practice=score(6))


def evaluate(packet, report, *, quick=False):
    if report.exists():
        raise FileExistsError(report)
    import torch
    from native_gate import predictions, APP as INSTALLED
    from prime.replay_tuned import APP, stage, decode
    from prime.local_transfer import write_reader, half_bytes

    app = APP if APP.is_dir() else INSTALLED.parents[2]
    train, test = read_rows(evaluation=True, quick=quick)
    count = len(test)
    update = torch.load(packet, map_location="cpu", weights_only=True)
    pooled = update.get("encoder_sha256") == POOLED_SHA
    if update.get("encoder_sha256") not in (TAL_SHA, POOLED_SHA) or update.get("training_sha256") != identity(train):
        raise ValueError("Training corpus or checkpoint changed")
    weight = update["weights"]["proj_encoder.weight"]
    if weight.shape != (768, 512) or weight.dtype != torch.float32:
        raise ValueError("Invalid projection")
    research = (SERVER/"data/prime-pilot/pooled/voiced4.safetensors" if pooled
                else HOME/"Research/multiview3.safetensors")
    data = research.read_bytes()
    if hashlib.sha256(data).hexdigest() != (POOLED_READER_SHA if pooled else RESEARCH_SHA):
        raise ValueError("Unknown research reader")
    size = 8 + int.from_bytes(data[:8], "little")
    span = [size+x for x in json.loads(data[8:size])["projection.weight"]["data_offsets"]]
    with TemporaryDirectory() as work:
        folder = Path(work)
        write_reader(folder, data, span, half_bytes(weight))
        for i, (_, pixels) in enumerate(test):
            (folder / f"{i}.gray").write_bytes(pixels)
        (folder / "manifest.json").write_text(json.dumps([dict(id=str(i), reference="hidden") for i in range(count)]))
        readings = {k: predictions(folder, SERVER / f"data/eval5k/{k}.bin", count, executable=app / "Contents/MacOS/LipSync") for k in ["base","personal"]}
        readings["stock"] = readings.pop("base")
        for key, model in [("research", research), ("candidate", folder / "MacReader.safetensors")]:
            with TemporaryDirectory(dir=folder) as scratch:
                exe, _ = stage(model, Path(scratch), app=app)
                readings[key] = [line[2] if len(line) > 2 else "" for line in decode(exe, folder, count)]
    result = (quick_scores if quick else compare)([t for t, _ in test], readings)
    result["encoder"] = "voiced4" if pooled else "multiview3"
    with report.open("x") as out:
        json.dump(result, out)
    print(json.dumps(result))


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--recipient", type=Path)
    mode.add_argument("--evaluate", type=Path)
    parser.add_argument("--quick", action="store_true", help="Use 10 new training holds and 6 local checks")
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if args.recipient:
        bundle = package(read_rows(quick=args.quick)[0], quick=args.quick)
        with args.output.open("xb") as stream:
            subprocess.run(["openssl", "cms", "-encrypt", "-binary", "-aes-256-cbc", "-outform",
                            "DER", str(args.recipient)], input=bundle, stdout=stream, check=True)
    else:
        evaluate(args.evaluate, args.output, quick=args.quick)
