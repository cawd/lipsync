"""Evaluate the previous fixed 48-clip speaker fit on additional silent sessions."""
from collections import Counter
import argparse
import json
import os
from pathlib import Path
import shutil
import tempfile

from eval5k import WORK, APP, digest, restore
from native_gate import predictions
from progress import save
from silent_study import training_set
from train import word_errors


def measure(training, weights):
    source = WORK/"inputs"/"soni"
    dest = WORK/"soni-followup"
    dest.mkdir(mode=0o700, exist_ok=True)
    if len(training_set(training, source)) != 48:
        raise ValueError("Expected the original 48 recordings with no overlap")
    if digest(weights/"stock.bin") != digest(WORK/"base.bin"):
        raise ValueError("Different stock projection")
    reader = digest(APP)
    if reader != json.loads((WORK/"frozen.json").read_bytes())[str(APP)]:
        raise ValueError("Use the same executable as the paired run")
    examples = json.loads((source/"manifest.json").read_bytes())
    selected = {r["id"]:r["sha256"] for r in json.loads((WORK/"selection.json").read_bytes())["inputs"]
                if r["group"]=="soni"}
    if len(examples)!=650 or len(selected)!=650:
        raise ValueError("Expected 13 sessions, 50 examples per session")
    identity = dict(reader=reader, weights=digest(weights/"silent.bin"),
                    manifest=digest(training/"manifest.json"), selection=digest(WORK/"selection.json"))
    stamp = dest/"identity"
    if stamp.exists() and json.loads(stamp.read_bytes()) != identity:
        raise ValueError("Changed input or projection")
    save(stamp,json.dumps(identity))
    for i in range(0,len(examples),25):
        out = dest/f"{i:04d}.json"
        if out.exists():
            continue
        batch = examples[i:i+25]
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            for j,r in enumerate(batch):
                target = folder/f"{j}.gray"
                shutil.copyfile(source/(r["id"]+".gray"),target)
                if digest(target)!=selected[r["id"]]:
                    raise ValueError("Unexpected video")
            save(folder/"manifest.json",json.dumps([dict(id=str(j),reference="hidden") for j in range(len(batch))]))
            texts = predictions(folder,weights/"silent.bin",len(batch))
            save(out,json.dumps({selected[r["id"]]:word_errors(r["reference"], text)
                                for r,text in zip(batch,texts,strict=True)}))
            print(i+len(batch),"scored",flush=True)


def report():
    scores = {}
    for f in (WORK/"soni-followup").glob("*.json"):
        scores.update(json.loads(f.read_bytes()))
    result = Counter()
    for row in restore():
        if row["group"]=="soni" and row["hash"] in scores:
            before = row["base"]["errors"]
            after = scores[row["hash"]]
            result.update(dict(pairs=1,words=row["words"],stock=before,adapted=after,
                               stockExact=int(before==0),adaptedExact=int(after==0),
                               wins=int(before>after),losses=int(after>before)))
    print(len(scores),"predictions",dict(result))
    if result["pairs"]==650:
        save(WORK/"soni-followup-results.json",json.dumps(result))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--training",type=Path)
    parser.add_argument("--weights",type=Path,default=Path(__file__).resolve().parent/"models/experiments/sonispeech-48")
    args = parser.parse_args()
    os.umask(0o077)
    if args.training:
        measure(args.training,args.weights)
    report()
