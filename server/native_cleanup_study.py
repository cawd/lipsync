"""Run the exact Swift fallback scorer on a stream of completed paired batches."""
import argparse
from collections import Counter, defaultdict
import json
import os
from pathlib import Path
from subprocess import Popen, PIPE
import time

from eval5k import WORK, TARGET, digest
from progress import ROOT, save
from train import word_errors


def score(items, process, refs):
    # An edited or empty transcript cannot be changed by the fallback.
    inputs = []
    for row in items:
        reading = row["personal"]
        beams = reading["beams"]
        clean = reading["clean"]
        inputs.append(dict(text=clean, alternatives=beams[1:], mock=False,
                           original=None if beams and clean == beams[0] else ""))
    process.stdin.write(json.dumps(inputs)+"\n")
    process.stdin.flush()
    outputs = json.loads(process.stdout.readline())
    totals = Counter(clips=len(items), wins=0, losses=0, changed=0)
    elapsed = []
    for row, result in zip(items, outputs, strict=True):
        original = row["personal"]
        if result["text"] not in [original["clean"], *original["beams"]]:
            raise ValueError("The scorer introduced new text")
        if result["ms"]:
            elapsed.append(result["ms"])
        before = original["cleanErrors"]
        after = word_errors(refs[row["id"]], result["text"])
        totals.update(dict(words=row["words"], before=before, after=after, wins=int(before>after),
                           losses=int(before<after), changed=int(result["text"]!=original["clean"]),
                           exact=int(after==0), previousExact=int(before==0)))
    return dict(group=items[0]["group"], scores=totals, ms=elapsed)


def run(path, follow):
    program = path / "check"
    stamp = [digest(program), digest(path/"LipMasked.txt")]
    stamp.extend(digest(p) for p in sorted((path/"LipMasked.mlmodelc").rglob("*")) if p.is_file())
    dest = WORK/"swift-rescore"
    dest.mkdir(mode=0o700, exist_ok=True)
    identity = dest/"identity"
    if identity.exists() and json.loads(identity.read_bytes()) != stamp:
        raise ValueError("Program or model changed. Use a new output directory.")
    save(identity, json.dumps(stamp))
    refs = {}
    with Popen([program, path], text=True, stdin=PIPE, stdout=PIPE) as process:
        while True:
            groups = defaultdict(Counter)
            times = []
            for filename in sorted((WORK/"scores").glob("*.json")):
                output = dest / filename.name
                if not output.exists():
                    items = json.loads(filename.read_bytes())
                    group = items[0]["group"]
                    if group not in refs:
                        folder = WORK/"inputs"/group
                        refs[group] = {r["id"]: r["reference"] for r in json.loads((folder/"manifest.json").read_bytes())}
                    save(output, json.dumps(score(items, process, refs[group])))
                batch = json.loads(output.read_bytes())
                groups[batch["group"]].update(batch["scores"])
                times.extend(batch["ms"])
            count = sum(g["clips"] for g in groups.values())
            times.sort()
            summary = dict(scored=count, calls=len(times), groups=groups,
                           msPerClip=round(sum(times)/max(count,1),2),
                           p50=times[len(times)//2] if times else 0,
                           p95=times[int(.95*len(times))] if times else 0)
            save(WORK/"swift-results.json", json.dumps(summary))
            if not follow or count >= TARGET or json.loads((ROOT/"eval5k.json").read_bytes())["state"] in ("failed","paused"):
                print(json.dumps(summary))
                return
            time.sleep(15)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--follow", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    run(args.folder.resolve(), args.follow)
