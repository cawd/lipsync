"""Compare one selected public checkpoint with stock using identical GPU CTC decoding.

Run on the training GPU from the server directory. The locked data folder must
contain soni/ and tal/ with the two frozen public manifests and mouth crops.
Only aggregate scores are printed. There is no fitting or checkpoint search.
"""
import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
from types import SimpleNamespace

import torch
import evaluate as ev

ft = ev.ft


def read_scores(model, batches):
    result = []
    for batch, references in batches:
        ids, _ = ev.predict(model.video, batch, False)
        for (x, _), ref, path in zip(batch, references, ids.tolist(), strict=True):
            hypothesis = ev.greedy(path[:len(x)], model.tokens)
            result.append((len(ev.words(ref)), ev.word_errors(ref, hypothesis)))
    return result


def cohort(root, group, model, batch_size):
    cfg = SimpleNamespace(data=root/group, device="cuda", limit=None, batch_size=batch_size)
    rows = json.loads((cfg.data/"manifest.json").read_bytes())
    if len(rows) != {"soni":650, "tal":82}[group]:
        raise ValueError("Incomplete test group")
    batches, fingerprint = ev.cache_data(cfg, model)
    keys = []
    for row in sorted(rows, key=lambda r: (cfg.data/(r["id"]+".gray")).stat().st_size):
        key = row["id"]
        if group == "soni":
            unit = int(key.split("_")[1]) // 50
        else:
            unit = "TaL1" if key.startswith("TaL1_day") else key.split("_")[1]
        keys.append(unit)
    if len(set(keys)) != {"soni":13,"tal":82}[group]:
        raise ValueError("Unexpected session or speaker split")
    return batches, keys, fingerprint


def summarize(a, b, keys):
    units = defaultdict(lambda:[0,0])
    for (n,x), (m,y), key in zip(a, b, keys, strict=True):
        if n != m:
            raise ValueError("Mismatched reference lengths")
        units[key][0] += n
        units[key][1] += y - x
    blocks = torch.tensor(list(units.values()), dtype=torch.float64)
    draws = torch.randint(len(blocks),(4000,len(blocks)),generator=torch.Generator().manual_seed(42))
    counts, deltas = blocks[draws].sum(1).unbind(1)
    interval = torch.quantile(100*deltas/counts, torch.tensor([.025,.975],dtype=torch.float64))
    words = sum(n for n,e in a)
    return dict(clips=len(a), words=words, stock=sum(e for n,e in a), trial=sum(e for n,e in b),
                stockExact=sum(e==0 for n,e in a), trialExact=sum(e==0 for n,e in b),
                improved=sum(y<x for (_,x),(_,y) in zip(a,b,strict=True)),
                hurt=sum(y>x for (_,x),(_,y) in zip(a,b,strict=True)),
                stockReward=sum(max(0.,1-e/n) for n,e in a)/len(a),
                trialReward=sum(max(0.,1-e/n) for n,e in b)/len(b),
                clusters=len(units), deltaWER95PP=interval.tolist())


@torch.inference_mode()
def compare(group, packet, args):
    from avsr import Recognizer
    model = Recognizer(training=True)
    model.video.to("cuda").eval()
    batches, keys, fingerprint = cohort(args.data, group, model, 6)
    if fingerprint == packet["dataset_sha256"]:
        raise ValueError("Invalid test split")
    before = read_scores(model, batches)
    expected = ft.configure(model.video, SimpleNamespace(
        layers=packet["layers"], train_projection=packet["train_projection"]))
    if set(expected) != set(packet["weights"]):
        raise ValueError("Unexpected parameters")
    model.video.load_state_dict(packet["weights"], strict=False)
    after = read_scores(model, batches)
    return summarize(before, after, keys) | dict(dataset_sha256=fingerprint)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", action="store_true", required=True)
    for name in ("base", "data", "checkpoint"):
        parser.add_argument("--"+name, required=True, type=Path)
    args = parser.parse_args()
    for key in ("base","data","checkpoint"):
        setattr(args,key,ft.public_path(getattr(args,key)))
    torch.set_num_threads(2)
    os.environ["LIPSYNC_MODEL"] = str(args.base)
    packet = torch.load(args.checkpoint, map_location="cpu", weights_only=True)
    with args.base.open("rb") as f:
        if not packet["complete"] or packet["base_sha256"] != hashlib.file_digest(f,"sha256").hexdigest():
            raise ValueError("Invalid selected model")
    with args.checkpoint.open("rb") as f:
        result = dict(checkpoint=hashlib.file_digest(f,"sha256").hexdigest(), decoder="greedy_ctc")
    from avsr import Recognizer
    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = {k:pool.submit(compare,k,packet,args) for k in ("soni","tal")}
        result.update({k:f.result() for k,f in jobs.items()})
    print(json.dumps(result),flush=True)


if __name__ == "__main__":
    main()
