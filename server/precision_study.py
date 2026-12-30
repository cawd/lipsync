"""Cross-check a staged reader against 360 deterministically selected paired clips.

Reads trial app and frozen personal weights. Never writes main scores or publishes.
"""
from argparse import ArgumentParser
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import shutil
import tempfile

import eval5k as e
from progress import save


def selection():
    examples = json.loads((e.WORK/"selection.json").read_bytes())["inputs"]
    for group in ("wild", "tal", "soni"):
        rows = [r for r in examples if r["group"] == group]
        if group == "wild":
            rows = rows[100:2615]
        if group == "tal":
            rows = [r for r in rows if not r["id"].startswith(("TaL80_01fi_", "TaL80_03mn_"))]
        yield group, sorted(rows, key=lambda x: hashlib.sha256(("qkv1"+x["sha256"]).encode()).digest())[:120]


def measure(app, target):
    e.APP = app
    target.mkdir(mode=0o700, exist_ok=True, parents=True)
    reader = app.parents[1]/"Resources/MacReader.safetensors"
    identity = {str(p): e.digest(p) for p in [app, reader, e.WORK/"personal.bin"]}
    stamp = target / "model.json"
    if stamp.exists() and json.loads(stamp.read_bytes()) != identity:
        raise ValueError("Choose a new results folder for a different model")
    save(stamp, json.dumps(identity))
    for group, rows in selection():
        root = e.WORK/"inputs"/group
        refs = {r["id"]:r["reference"] for r in json.loads((root/"manifest.json").read_bytes())}
        for start in range(0, len(rows), 40):
            out = target/f"{group}-{start}.json"
            if out.exists():
                continue
            batch = rows[start:start+40]
            with tempfile.TemporaryDirectory() as path:
                folder = Path(path)
                for i, row in enumerate(batch):
                    dest = folder/f"{i}.gray"
                    shutil.copyfile(root/(row["id"]+".gray"),dest)
                    if e.digest(dest) != row["sha256"]:
                        raise ValueError("Changed video")
                save(folder/"manifest.json", json.dumps(
                    [dict(id=str(i), reference="hidden") for i in range(len(batch))]))
                predictions = e.decode("personal",folder,len(batch))
                records = {r["sha256"]: e.score(refs[r["id"]], p[1], p[2:])["errors"]
                           for r,p in zip(batch,predictions,strict=True)}
                save(out,json.dumps(records))
                print(group, start+len(records), flush=True)


def report(target):
    previous = {r["hash"]:r["personal"]["errors"] for r in e.restore()}
    for group, rows in selection():
        results = Counter()
        trial = {}
        for f in target.glob(group+"-*.json"):
            trial.update(json.loads(f.read_bytes()))
        for row in rows:
            key = row["sha256"]
            if key in previous and key in trial:
                a,b = previous[key],trial[key]
                results.update(dict(pairs=1,words=row["words"],original=a,trial=b,wins=int(b<a),
                                    losses=int(b>a),originalExact=int(a==0),trialExact=int(b==0)))
        print(group,dict(results))


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("target",type=Path)
    parser.add_argument("--app",type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    if args.app:
        measure(args.app.resolve(), args.target)
    report(args.target)
