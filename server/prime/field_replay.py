"""Private Mac-only check across calibration, practice and later messages.

Pass --midpoint to measure one fixed half-strength projection on Quick's
unchanged visual encoder. Reports only aggregate errors. No model installation.
"""
import argparse
import hashlib
import json
import os
import subprocess
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from prime.practice import HOME, RESEARCH_SHA, read_rows
from prime.replay_tuned import APP, decode, score, stage
from light_study import ROOT, snapshot
from samples import validate_frames
from train import _phrase_key

QUICK = "6ad300de65798805da154bf8071154a0706ae4717d8683df4d2a849193221219"


def midpoint(data, other):
    """Fail if any non-projection tensor or even the container header differs."""
    length = int.from_bytes(data[:8], "little") + 8
    item = json.loads(data[8:length])["projection.weight"]
    start, end = [length + i for i in item["data_offsets"]]
    if (item["dtype"] != "F16" or item["shape"] != [768, 512]
            or not length <= start < end <= len(data) or end-start != 768*512*2
            or data[:start] != other[:start] or data[end:] != other[end:]):
        raise ValueError("Both readers must use the same encoder and format")
    a, b = (np.frombuffer(buf[start:end], dtype="<f2").astype(np.float32) for buf in (data, other))
    weight = ((a+b)*.5).astype("<f2")
    if not np.isfinite(weight).all():
        raise ValueError("Non-finite midpoint")
    return data[:start] + weight.tobytes() + data[end:]


def populations():
    os.environ["LIPSYNC_DATA"] = str(ROOT)
    train, test = read_rows(quick=True, evaluation=True)
    (_, _, _, _, recent), feedback = snapshot()
    fit = train + feedback
    held = test + recent
    if (len(fit) != 42 or len(test) != 12 or not recent or
            len({v for _, v in fit+held}) != len(fit+held) or
            {_phrase_key(t) for t, _ in fit} & {_phrase_key(t) for t, _ in held}):
        raise ValueError("Check cohort sizes and overlap")
    return fit, dict(calibration=test[:6], practice=test[6:], later=recent)


def replay(model, cohorts):
    with TemporaryDirectory() as tmp:
        folder = Path(tmp)
        examples = [row for subset in cohorts.values() for row in subset]
        for i, (_, pixels) in enumerate(examples):
            validate_frames(pixels)
            (folder/f"{i}.gray").write_bytes(pixels)
        count = len(examples)
        (folder/"manifest.json").write_text(json.dumps([dict(id=str(i),reference="hidden") for i in range(count)]))
        exe, sha = stage(model, folder, app=APP)
        result = decode(exe, folder, count)
        offset = 0
        scores = {}
        for key, rows in cohorts.items():
            end = offset + len(rows)
            scores[key] = score([t for t, _ in rows], result[offset:end])
            offset = end
        return dict(sha256=sha, cohorts=scores)


def recall(cohorts, reader="Quick"):
    """Run chronological memory replay and then test unrelated held phrases."""
    rows = cohorts["calibration"] + cohorts["practice"]
    with TemporaryDirectory() as tmp:
        folder = Path(tmp)
        manifest = []
        for i, (text, pixels) in enumerate(rows):
            validate_frames(pixels)
            (folder/f"{i}.gray").write_bytes(pixels)
            manifest.append(dict(id=str(i), reference=text))
        (folder/"manifest.json").write_text(json.dumps(manifest))
        env = {k:v for k,v in os.environ.items() if not k.startswith("LIPSYNC_")}
        env["LIPSYNC_RECALL_NEGATIVES"] = tmp
        env["LIPSYNC_STUDY_READER"] = reader
        subprocess.run([APP/"Contents/MacOS/LipSync", "--study-reader", "--recall"],
                       env=env, check=True, timeout=180)


def dual(cohorts, *, search=False, verify=False, quick=False, route=False):
    """Measure one decoder pass after combining compatible frozen visual states."""
    policies = (["original", "beam12", "beam24", "beam40", "attention", "alignment", "length"]
                if search else ["original", "withQuick", "withResearch"])
    if route:
        policies = ["original", "routeQuick", "routeResearch"]
    if verify:
        policies = ["original", "attention"]
    with TemporaryDirectory() as tmp:
        folder = Path(tmp)
        rows = [row for subset in cohorts.values() for row in subset]
        for i, (_, pixels) in enumerate(rows):
            validate_frames(pixels)
            (folder/f"{i}.gray").write_bytes(pixels)
        (folder/"manifest.json").write_text(json.dumps(
            [dict(id=str(i), reference="hidden") for i in range(len(rows))]))
        env = {k:v for k,v in os.environ.items() if not k.startswith("LIPSYNC_")}
        env.update(LIPSYNC_PRINT_BEAMS="1", LIPSYNC_BENCHMARK=str(folder),
                   LIPSYNC_STUDY_PROJECTION=str(Path(__file__).resolve().parents[1]/"data/eval5k/personal.bin"),
                   LIPSYNC_POLICIES=",".join(policies))
        exe = APP/"Contents/MacOS/LipSync"
        if quick:
            env.pop("LIPSYNC_STUDY_PROJECTION")
            exe, sha = stage(HOME/"Research/quick-20261225/MacReader.safetensors", folder, app=APP)
            if sha != QUICK:
                raise ValueError("Unexpected Quick model")
        proc = subprocess.run([exe,"--study-reader"], env=env,
                              text=True, capture_output=True, check=True, timeout=240)
        summary, lines = {}, []
        for line in proc.stdout.splitlines():
            if line.startswith('["'):
                lines.append(json.loads(line))
            elif " median ms " in line:
                if " missing 0 " not in line or [r[0] for r in lines] != [str(i) for i in range(len(rows))]:
                    raise ValueError("Missing or reordered clip")
                stats = dict(median_ms=int(line.split()[-1]))
                start = 0
                for name, subset in cohorts.items():
                    end = start + len(subset)
                    stats[name] = score([ref for ref,_ in subset], lines[start:end])
                    start = end
                summary[line.split()[0]] = stats
                lines = []
        if list(summary) != policies or lines:
            raise ValueError("Missing replay policy")
        return summary


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument("--midpoint", action="store_true")
    choice.add_argument("--model", type=Path)
    choice.add_argument("--dual", action="store_true")
    choice.add_argument("--recall", action="store_true")
    parser.add_argument("--recall-reader", choices=("Personal", "Research", "Quick"), default=None,
                        help="Only with --recall. Personal may already have trained on these corrections.")
    choice.add_argument("--search", action="store_true")
    choice.add_argument("--verify-attention", action="store_true")
    choice.add_argument("--route", action="store_true")
    opts = parser.parse_args()
    if opts.recall_reader and not opts.recall:
        parser.error("--recall-reader requires --recall")
    _, groups = populations()
    if opts.verify_attention:
        # The first ten practice takes were trained into Quick, but postdate Personal.
        # Compare them ONLY with the original frozen Personal projection.
        projection = Path(__file__).resolve().parents[1]/"data/eval5k/personal.bin"
        if any(projection.stat().st_mtime_ns >=
               (HOME/f"Practice-v1/session-1/take-{i}/native.gray").stat().st_mtime_ns
               for i in range(10)):
            raise ValueError("Check the chronology of the Personal checkpoint")
        train, _ = read_rows(quick=True, evaluation=True)
        print(json.dumps(dict(personal=dual({"extra":train[18:]},verify=True),
                              quick=dual(groups, verify=True, quick=True))))
        raise SystemExit
    if opts.recall:
        recall(groups, opts.recall_reader or "Quick")
        raise SystemExit
    if opts.dual or opts.search or opts.route:
        print(json.dumps(dual(groups, search=opts.search, route=opts.route)))
        raise SystemExit
    with TemporaryDirectory() as tmp:
        path = opts.model
        if opts.midpoint:
            research = HOME/"Research"
            base = (research/"multiview3.safetensors").read_bytes()
            quick = (research/"quick-20261225/MacReader.safetensors").read_bytes()
            if hashlib.sha256(base).hexdigest() != RESEARCH_SHA or hashlib.sha256(quick).hexdigest() != QUICK:
                raise ValueError("Unexpected model digest")
            path = Path(tmp)/"midpoint.safetensors"
            path.write_bytes(midpoint(base, quick))
        print(json.dumps(replay(path, groups)))
