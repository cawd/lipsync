"""Compare fixed native and reconstructed Practice views on the signed Mac reader.

No app launch, configuration change, camera capture or network endpoint. All
temporary pixels stay in a new private folder. Labels stay in this process.
The early ten Practice examples trained Quick, so never combine its two strata.
Repeated single frames are artificial negative controls, not still-camera video.
"""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
from tempfile import TemporaryDirectory

import numpy as np

server = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(server), str(server.parent / "scripts")]
from prime.practice import HOME, read_rows
from prime.replay_tuned import APP, score, validate_frames, word_errors, words
from recrop_wide import study

SIZE = 88 * 88


def simulated_rest(data, noisy):
    validate_frames(data)
    n = len(data) // SIZE
    # Use review-independent timing: the first frame of every hold.
    still = data[:SIZE] * n
    if not noisy:
        return still
    rng = np.random.default_rng(42)
    pixels = np.frombuffer(still, dtype=np.uint8)
    noise = np.rint(rng.normal(0, 1.5, len(pixels))).astype(np.int16)
    return np.clip(pixels.astype(np.int16) + noise, 0, 255).astype(np.uint8).tobytes()


def decode(reader, videos, root):
    if reader not in ("Personal", "Quick") or not videos:
        raise ValueError("Expected a reader and a nonempty cohort")
    env = {k:v for k,v in os.environ.items() if not k.startswith("LIPSYNC_")}
    env.update(LIPSYNC_BENCHMARK=str(root), LIPSYNC_PRINT_BEAMS="1",
               LIPSYNC_STUDY_READER=reader, LIPSYNC_STUDY_TIMINGS="1", LIPSYNC_POLICIES="original")
    for i, data in enumerate(videos):
        validate_frames(data)
        with (root / f"{i}.gray").open("xb") as f:
            f.write(data)
    manifest = [dict(id=str(i), reference="hidden") for i in range(len(videos))]
    (root / "manifest.json").write_text(json.dumps(manifest))
    res = subprocess.run([APP/"Contents/MacOS/LipSync", "--study-reader"], env=env,
                         check=True, text=True, capture_output=True, timeout=240)
    logs = res.stdout.splitlines()
    rows = [json.loads(line) for line in logs if line.startswith('["')]
    times = [line.split() for line in logs if line.startswith("study-ms original ")]
    order = [r["id"] for r in manifest]
    if (logs.count("study-reader " + reader) != 1 or " missing 0 " not in res.stdout
            or [r[0] for r in rows] != order or [t[2] for t in times] != order
            or not all(2 <= len(r) <= 5 and all(isinstance(s, str) for s in r) for r in rows)):
        raise ValueError("Incomplete or reordered native evaluation")
    return rows, [float(t[-1]) for t in times]


def assess(labels, rows, times):
    if not len(labels) == len(rows) == len(times):
        raise ValueError("Score requires paired arrays")
    raw = [word_errors(ref, (r[2:] or [""])[0]) for r, ref in zip(rows, labels, strict=True)]
    best = [min(word_errors(ref, option) for option in r[2:] or [""])
            for r, ref in zip(rows, labels, strict=True)]
    return dict(**score(labels, rows), best3=sum(best), exact_best3=best.count(0),
                empty=sum(not any(words(o) for o in r[2:]) for r in rows),
                median_ms=round(statistics.median(times), 2)), raw


def replay(reader):
    train, check = read_rows(quick=True, evaluation=True)
    practice = train[18:] + check[6:]
    if len(train) != 28 or len(check) != 12 or len(practice) != 16:
        raise ValueError("Expected 16 archived Practice holds")
    native = [p for _, p in practice]
    with TemporaryDirectory(prefix="lipsync-views-") as tmp:
        root = Path(tmp)
        output = root / "reconstructed"
        meta = study(HOME / "Practice-v1/session-1", len(practice), output)
        stable = [(output / f"{i}.gray").read_bytes() for i in range(len(native))]
        if list(map(len, native)) != list(map(len, stable)):
            raise ValueError("Unpaired recrop")
        videos = [pixels for pair in zip(native, stable, strict=True) for pixels in pair]
        videos += [simulated_rest(p, noisy) for noisy in (False, True) for p in native]
        rows, times = decode(reader, videos, root)
    results = dict(reader=reader, cohort=meta, protocol="paired_practice_v1")
    for key, start, end in (("early", 0, 10), ("later", 10, 16)):
        labels = [ref for ref, _ in practice[start:end]]
        metrics, errors = {}, []
        for i, arm in enumerate(("native", "stable_proxy")):
            mask = slice(2 * start + i, 2 * end, 2)
            metrics[arm], err = assess(labels, rows[mask], times[mask])
            errors.append(err)
        differences = [b-a for a,b in zip(*errors, strict=True)]
        results[key] = dict(**metrics, improved=sum(d < 0 for d in differences),
                            hurt=sum(d > 0 for d in differences), quick_training=(start == 0))
    for key, block in (("still", 2), ("still_noise", 3)):
        negatives = rows[block*16:(block+1)*16]
        results[key] = dict(count=len(negatives),
                            raw=sum(any(words(s) for s in r[2:]) for r in negatives),
                            cleaned=sum(bool(words(r[1])) for r in negatives))
    return results


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("reader", choices=("Quick", "Personal"))
    print(json.dumps(replay(cli.parse_args().reader), sort_keys=True))
