"""Resumable, paired Mac evaluation. Never changes the installed app or model."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
import fcntl
import hashlib
import importlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time

from progress import ROOT, save
from train import word_errors
from cleanup import words

WORK = Path(__file__).resolve().parent / "data/eval5k"
APP = Path.home() / "Applications/LipSync.app/Contents/MacOS/LipSync"
TARGET = 5000
GROUPS = {"wild": "WildVSR", "tal": "TaL", "soni": "SoniSpeech", "acted": "CREMA-D"}
MODELS = ("base", "personal")
MEASURES = ("errors", "exact", "cleanErrors", "cleanExact", "best3", "helped", "hurt", "empty")


def digest(p):
    with p.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def freeze():
    # The user's model can keep learning during the run.
    meta = WORK / "frozen.json"
    if not meta.exists():
        if any((WORK / "scores").glob("*.json")):
            raise RuntimeError("Missing model identities for an existing run")
        from mac_adapter import export_projection
        from mac_learn import MODEL
        os.environ["LIPSYNC_MODEL"] = str(MODEL)
        with tempfile.TemporaryDirectory() as folder:
            os.environ["LIPSYNC_DATA"] = folder
            export_projection("base", WORK / "base.bin")
        shutil.copyfile(ROOT / "projection.bin", WORK / "personal.bin")
        resources = APP.parents[1] / "Resources"
        files = [APP, resources / "MacReader.safetensors", resources / "tokens.json",
                 *(p for p in (resources / "LipRanker.mlmodelc").rglob("*") if p.is_file()),
                 *(p for p in (resources / "LipMasked.mlmodelc").rglob("*") if p.is_file()),
                 *(p for p in [resources / "LipMasked.txt"] if p.is_file()),
                 *(WORK / (name + ".bin") for name in MODELS)]
        save(meta, json.dumps({str(p): digest(p) for p in files}))
    hashes = json.loads(meta.read_text())
    if any(digest(Path(p)) != fingerprint for p, fingerprint in hashes.items()):
        raise RuntimeError("Reader or frozen weights changed. Do not mix builds.")
    return hashes[str(APP)]


def score(reference, clean, beams):
    raw = word_errors(reference, beams[0] if beams else "")
    final = word_errors(reference, clean)
    return dict(errors=raw, exact=int(raw == 0), cleanErrors=final, cleanExact=int(final == 0),
                best3=min((word_errors(reference, b) for b in beams), default=raw),
                helped=int(final < raw), hurt=int(final > raw), empty=int(not beams),
                beams=beams, clean=clean)


def decode(model, folder, count):
    env = {k: v for k, v in os.environ.items() if not k.startswith("LIPSYNC_")}
    env.update(LIPSYNC_BENCHMARK=str(folder), LIPSYNC_STUDY_PROJECTION=str(WORK / (model + ".bin")),
               LIPSYNC_PRINT_BEAMS="1")
    run = subprocess.run([APP, "--study-reader"], env=env, text=True, capture_output=True,
                         timeout=max(240, count * 12), check=True)
    lines = [json.loads(line) for line in run.stdout.splitlines() if line.startswith('["')]
    if [a[0] for a in lines] != [str(i) for i in range(count)] or " missing 0 " not in run.stdout:
        raise RuntimeError("Incomplete reader output")
    return lines


def measure(batch, workers, installed):
    if digest(APP) != installed:
        raise RuntimeError("Reader changed during run")
    with tempfile.TemporaryDirectory(dir=WORK) as tmp:
        folder = Path(tmp)
        # Only anonymous IDs and a constant dummy reference enter either process.
        manifest = []
        for i, row in enumerate(batch):
            dest = folder / f"{i}.gray"
            shutil.copyfile(row["source"], dest)
            if digest(dest) != row["hash"]:
                raise ValueError("Video changed after selection")
            manifest.append(dict(id=str(i), reference="hidden"))
        save(folder / "manifest.json", json.dumps(manifest))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            results = list(pool.map(lambda name: decode(name, folder, len(batch)), MODELS))
    rows = []
    for i, row in enumerate(batch):
        item = {k: row[k] for k in ("id", "group", "hash", "words")}
        for name, readings in zip(MODELS, results):
            _, clean, *beams = readings[i]
            item[name] = score(row["reference"], clean, beams)
        rows.append(item)
    return rows


def inputs(source, group, seen, keys):
    folder = source / group
    manifest = folder / "manifest.json"
    if not manifest.exists():
        manifest = folder / "ready.json"
    if not manifest.exists():
        return
    for row in json.loads(manifest.read_text()):
        key, reference = row["id"], row["reference"]
        if (group, key) in keys or not re.fullmatch(r"[a-zA-Z0-9._-]+", key):
            continue
        file = folder / (key + ".gray")
        if not file.is_file() or file.is_symlink():
            continue
        frames, remainder = divmod(file.stat().st_size, 7744)
        n = len(words(reference))
        if remainder or not 5 <= frames <= 375 or not n:
            continue
        sha = digest(file)
        if sha in seen:
            continue
        seen.add(sha)
        keys.add((group, key))
        yield dict(id=key, hash=sha, source=file, group=group, words=n, reference=reference)


def summarize(rows):
    groups = []
    for key, name in GROUPS.items():
        cohort = [r for r in rows if r["group"] == key]
        if not cohort:
            continue
        group = dict(name=name, clips=len(cohort), words=sum(r["words"] for r in cohort))
        for model in MODELS:
            group[model] = {m: sum(r[model][m] for r in cohort) for m in MEASURES}
        groups.append(group)
    return groups


def publish(rows, state, eta=None):
    now = datetime.now().astimezone().isoformat(timespec="seconds")
    summary = dict(state=state, target=TARGET, updated=now, etaSeconds=eta, groups=summarize(rows))
    print(now, state, len(rows), "paired", "remaining seconds", eta, flush=True)
    save(ROOT / "eval5k.json", json.dumps(summary))
    # Don't hold up real training. The trainer itself also refreshes the page.
    try:
        import progress
        with (ROOT / ".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            importlib.reload(progress).publish(ROOT)
    except BlockingIOError:
        pass
    except Exception as exc:
        print("Dashboard refresh skipped", type(exc).__name__, flush=True)


def restore():
    rows = []
    for file in sorted((WORK / "scores").glob("*.json")):
        rows.extend(json.loads(file.read_text()))
    if len({row["hash"] for row in rows}) != len(rows) or len(rows) > TARGET:
        raise ValueError("Inconsistent checkpoint")
    return rows


def run(args):
    rows = restore()
    if len(rows) == TARGET:
        publish(rows, "complete", 0)
        return
    if not any((args.source / key / file).is_file() for key in GROUPS
               for file in ("ready.json", "manifest.json")):
        publish(rows, "failed")
        raise RuntimeError("Prepare the evaluation inputs before starting")
    seen = {r["hash"] for r in rows}
    keys = {(r["group"], r["id"]) for r in rows}
    start, initial = time.monotonic(), len(rows)
    publish(rows, "preparing")
    try:
        installed = freeze()
        while len(rows) < TARGET:
            # Use acted footage only after silent and in-the-wild manifests are complete.
            order = ("wild", "tal", "soni", "acted")
            found = False
            for key in order:
                if key == "acted" and not all((args.source / g / "manifest.json").exists() for g in order[:-1]):
                    continue
                stream = inputs(args.source, key, seen, keys)
                while len(rows) < TARGET:
                    from itertools import islice
                    size = min(args.batch if rows else 10, TARGET - len(rows))
                    batch = list(islice(stream, size))
                    if not batch:
                        break
                    found = True
                    paired = measure(batch, args.workers, installed)
                    save(WORK / "scores" / f"{len(rows):05d}.json", json.dumps(paired))
                    rows.extend(paired)
                    elapsed = time.monotonic() - start
                    eta = round((TARGET - len(rows)) * elapsed / (len(rows) - initial))
                    publish(rows, "complete" if len(rows) == TARGET else "running", eta)
            if not found:
                if all((args.source / g / "manifest.json").exists() for g in GROUPS):
                    raise RuntimeError("More distinct valid recordings required")
                time.sleep(12)
    except KeyboardInterrupt:
        publish(rows, "paused")
    except Exception:
        publish(rows, "failed")
        raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=Path("/tmp/ls5k"))
    parser.add_argument("--batch", type=int, default=40)
    parser.add_argument("--workers", type=int, choices=(1, 2), default=2)
    args = parser.parse_args()
    if not 1 <= args.batch <= 200:
        parser.error("Batch size must be 1 to 200")
    os.umask(0o077)
    (WORK / "scores").mkdir(parents=True, exist_ok=True)
    with (WORK / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(args)
