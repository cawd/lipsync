"""Check blind compression of low-motion stretches using a training-only threshold."""
import argparse
import json
import os
from pathlib import Path
from types import SimpleNamespace

import torch

if __package__:
    from . import motion_study as motion
else:
    import motion_study as motion


def activity(x):
    return 1 - torch.nn.functional.cosine_similarity(x[1:].float(),x[:-1].float(),dim=1)


def reduce_hold(x, threshold):
    if len(x)<200:
        return x,x
    distance = activity(x)
    # Protect the ends and every other position to retain timing anchors.
    positions = torch.arange(1,len(x)-1,2,device=x.device)
    worst = torch.maximum(distance[positions-1],distance[positions])
    selected = positions[worst.argsort()[:len(x)//3]]
    drop = selected[torch.maximum(distance[selected-1],distance[selected]) < threshold]
    if not len(drop):
        return x,x
    mask = torch.ones(len(x),dtype=torch.bool,device=x.device)
    mask[drop] = False
    count = len(x)-len(drop)
    uniform = torch.linspace(0,len(x)-1,count,device=x.device).round().long()
    return x[mask],x[uniform]


@torch.inference_mode()
def score(model,threshold,split):
    args = SimpleNamespace(data=Path(split),device="cuda",batch_size=6,limit=None)
    batches,digest = motion.beam.ev.cache_data(args,model)
    if digest!={"dev":motion.paired.SPLIT,"test":motion.front.TEST}[split]:
        raise ValueError("Wrong cohort")
    refs = [ref for _,labels in batches for ref in labels]
    rows = [x for batch,_ in batches for x,_ in batch]
    original = motion.beam.predict(model,batches,6)
    selected = [(i,reduce_hold(x,threshold)) for i,x in enumerate(rows) if len(x)>=200]
    affected = [(i,both) for i,both in selected if len(both[0])!=len(rows[i])]
    report = {}
    for j,name in enumerate(["dwell","uniform","prior"]):
        answers = original.copy()
        if j<2:
            for i in range(0,len(affected),6):
                chunk = affected[i:i+6]
                inputs = [(x[j],None) for _,x in chunk]
                paths = motion.beam.predict(model,[(inputs,[])],6)
                for (idx,_),p in zip(chunk,paths,strict=True):
                    answers[idx]=p
        report[name],_ = motion.paired.metrics(refs,answers)
    if report["prior"]["errors"]!={"dev":435,"test":560}[split]:
        raise ValueError("Baseline mismatch")
    report.update(changed=len(affected),before=sum(len(rows[i]) for i,_ in affected),
                  after=sum(len(x[0]) for _,x in affected))
    motion.front.log("scores",split=split,**report)
    return report


def main():
    model=motion.init()
    groups=motion.load_training(model)
    # No labels, speaker information, reference lengths or test statistics.
    cutoff=torch.cat([activity(x) for g in groups for x,_,_ in g]).quantile(.50).item()
    dev=score(model,cutoff,"dev")
    info=dict(cutoff=cutoff,dev=dev)
    if any(dev[k]["errors"]<435 and dev[k]["exact"]>=5 for k in ("dwell","uniform")):
        info["test"]=score(model,cutoff,"test")
    motion.write("compression",info)


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.parse_args()
    os.umask(0o077)
    main()
