"""Confirm duration threshold on separate, previously recorded longer public clips."""
import argparse
import json
import os
from pathlib import Path
from statistics import median
from types import SimpleNamespace
import time

import torch

if __package__:
    from . import fewshot_study as few
    from .dwell_check import reduce_hold, motion
else:
    import fewshot_study as few
    from dwell_check import reduce_hold, motion


def gated(x,cutoff):
    reduced,uniform = reduce_hold(x,cutoff)
    return (reduced,uniform) if len(reduced)*10<=len(x)*9 else (x,x)


def score(model,rows,cutoff,role):
    clips = few.features(model,rows)
    weights = None
    if role=="check":
        weight = few.learn(model,clips,few.support(rows)["soni"])
        weights = {r["user"]:weight for r in rows}
    held = sorted((r for r in rows if r["role"]==role),key=lambda r:len(clips[r["path"]]))
    base = few.predict(model,clips,held,weights,6)
    refs = [r["reference"] for r in held]
    people = [r["user"] for r in held]
    lengths = [len(few.beam.ev.words(ref)) for ref in refs]
    variants = {r["path"]:gated(clips[r["path"]],cutoff) for r in held}
    indices = [i for i,r in enumerate(held) if len(variants[r["path"]][0])<len(clips[r["path"]])]
    scores,costs,paired = {},{},{}
    scores["prior"],costs["prior"] = few.paired.metrics(refs,base)
    if scores["prior"]["errors"]!=dict(check=829,reserved=951)[role]:
        raise ValueError("Baseline changed")
    for j,key in enumerate(("dwell","uniform")):
        answers=base.copy()
        inputs = {k:v[j] for k,v in variants.items()}
        paths = few.predict(model,inputs,[held[i] for i in indices],weights,6)
        for i,path in zip(indices,paths,strict=True):
            answers[i]=path
        scores[key],costs[key] = few.paired.metrics(refs,answers)
        paired[key]=few.paired.compare(people,lengths,costs["prior"],costs[key])
    report = dict(scores=scores,paired=paired,changed=len(indices),
                  changed_users=len({people[i] for i in indices}))
    motion.front.log("transfer",role=role,**report)
    return report


@torch.inference_mode()
def speed(model,cutoff):
    entries,sha=motion.ft.dataset(SimpleNamespace(data=Path("dev"),limit=None),model)
    if sha!=few.paired.SPLIT:
        raise ValueError("Wrong speed cohort")
    rows = [r for r in entries if r[0]>=200]
    measurements = []
    for i,(n,path,digest,_) in enumerate([rows[0],*rows]):
        data=path.read_bytes()
        if motion.ft.hashlib.sha256(data).digest()!=digest:
            raise ValueError("Clip changed")
        x=torch.frombuffer(bytearray(data),dtype=torch.uint8).reshape(1,n,1,88,88)
        x=(x.cuda().float()/255-.421)/.165
        times=[[],[]]
        for j in ((0,1,1,0) if i%2 else (1,0,0,1)):
            torch.cuda.synchronize()
            start=time.perf_counter()
            features=model.video.frontend(x)[0]
            if j:
                features=gated(features,cutoff)[0]
            motion.beam.predict(model,[([(features,None)],[])],6)
            torch.cuda.synchronize()
            times[j].append(1000*(time.perf_counter()-start))
        if i:
            measurements.append([n,*map(median,times)])
    return dict(runs=measurements,prior_ms=median(a for n,a,b in measurements),
                trial_ms=median(b for n,a,b in measurements),paired_ms=median(b-a for n,a,b in measurements))


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.parse_args()
    os.umask(0o077)
    path = Path("few/index.json")
    if few.paired.digest(path)!=few.INDEX:
        raise ValueError("Wrong cohort")
    cutoff=json.loads(Path("compression.json").read_bytes())["cutoff"]
    model=motion.init()
    rows=json.loads(path.read_bytes())
    result = dict(timing=speed(model,cutoff))
    for view,role in [("tal","reserved"),("smoothed","check")]:
        result[role] = score(model,[r for r in rows if r["view"]==view],cutoff,role)
    motion.write("long",result)
