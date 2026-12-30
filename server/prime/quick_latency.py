"""Local-only Mac timing of the signed readers or archived Quick on existing private holds.

Never use the personal labels as decoder hints. Use counterbalanced
search order, same clip order for both widths. No data or predictions leave the Mac.
"""
import argparse
import json
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from prime.field_replay import APP, HOME, QUICK, populations, stage, score, validate_frames


def summarize(lines, groups, pair):
    before, after = pair
    times = {before: [], after: []}
    runs = []
    scored = {}
    examples = sum(len(g) for g in groups.values())
    readings, durations, order = [], [], []
    for line in lines:
        if line.startswith("study-ms "):
            _, policy, i, ms, decode = line.split()
            if int(i) != len(durations) or not 0 < float(decode) <= float(ms) < 60000:
                raise ValueError("Invalid clip timing")
            durations.append((policy, float(ms), float(decode)))
        elif line.startswith('["'):
            readings.append(json.loads(line))
        elif " median ms " in line:
            key = line.split()[0]
            if (" missing 0 " not in line or len(durations) != examples or
                    any(name != key for name, *_ in durations)
                    or any(len(r) < 3 or not r[2] or not all(isinstance(x, str) for x in r) for r in readings)
                    or [r[0] for r in readings] != [str(i) for i in range(examples)]):
                raise ValueError("Unpaired replay")
            runs.append(readings)
            if "original" in pair and any(a[2:] != b[2:] for a,b in zip(runs[0],readings)):
                raise ValueError("Stopping changed a prediction")
            order.append(key)
            times[key].append(durations)
            offset = 0
            metrics = {}
            for name, values in groups.items():
                metrics[name] = score([t for t, _ in values], readings[offset:offset+len(values)])
                offset += len(values)
            scored.setdefault(key, []).append(metrics)
            readings, durations = [], []
    if order != [before, after, after, before] or readings or durations:
        raise ValueError("Missing replay pass")
    # Discard the first item of each pass symmetrically for timing only.
    def timing(index):
        def paired(key):
            return [(x[index]+y[index])/2 for x,y in zip(*times[key], strict=True)][1:]
        a,b = paired(before), paired(after)
        return dict(clips_timed=len(a), median_ms={before:median(a), after:median(b)},
                    paired_ms=median(y-x for x,y in zip(a,b)), faster=sum(y<x for x,y in zip(a,b)))
    def changed(i,j):
        return sum(a[1]!=b[1] for a,b in zip(runs[i],runs[j],strict=True))
    return dict(scores=scored, through_cleanup=timing(1), decoder=timing(2),
                cleanup_repeat_changes={before:changed(0,3), after:changed(1,2)},
                cleanup_paired_changes=[changed(0,1),changed(3,2)])


def replay(pair, hints, reader=None):
    _, groups = populations()
    model = HOME / "Research/quick-20261225/MacReader.safetensors"
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        if reader:
            exe = APP/"Contents/MacOS/LipSync"
        else:
            exe, sha = stage(model, root, app=APP)
            if sha != QUICK:
                raise ValueError("Wrong Quick checkpoint")
        manifest = []
        for rows in groups.values():
            for _, pixels in rows:
                validate_frames(pixels)
                i = len(manifest)
                (root/f"{i}.gray").write_bytes(pixels)
                manifest.append(dict(id=str(i), reference="hidden"))
        (root/"manifest.json").write_text(json.dumps(manifest))
        env = {k:v for k,v in os.environ.items() if not k.startswith("LIPSYNC_")}
        env.update(LIPSYNC_BENCHMARK=tmp, LIPSYNC_PRINT_BEAMS="1", LIPSYNC_STUDY_TIMINGS="1",
                   LIPSYNC_POLICIES=",".join([*pair, *reversed(pair)]))
        if hints:
            env["LIPSYNC_SYNTHETIC_HINTS"] = "1"
        if reader:
            env["LIPSYNC_STUDY_READER"] = reader
        proc = subprocess.run([exe, "--study-reader"], env=env, check=True, capture_output=True,
                              text=True, timeout=180)
        lines = proc.stdout.splitlines()
        if reader and lines.count(f"study-reader {reader}") != 1:
            raise ValueError("Reader selection was not confirmed")
        print(json.dumps(dict(reader=reader or "Quick", synthetic_hints=hints, **summarize(lines,groups,pair))))


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--compare-width", action="store_true")
    cli.add_argument("--synthetic-hints", action="store_true")
    cli.add_argument("--signed-reader", choices=["Quick", "Personal"], help="Use the unmodified release bundle")
    args = cli.parse_args()
    replay(("exhaustive", "beam3" if args.compare_width else "original"), args.synthetic_hints, args.signed_reader)
