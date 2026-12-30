"""Can a full encoder update on a short public enrollment replace more data?"""
import argparse
import json
import os
from pathlib import Path
import random

import torch

if __package__:
    from . import fewshot_study as f
else:
    import fewshot_study as f


def tune(model, clips, samples):
    """Same seed, 4 passes, batch two. No gradient through the image network or decoder."""
    if len(samples) not in (4, 12) or any(r['role'] != 'fit' for r in samples):
        raise ValueError("Expected one enrollment")
    torch.manual_seed(42)
    rng = random.Random(42)
    net = model.video
    trainable = [p for key,p in net.named_parameters()
                 if key.startswith(('proj_encoder.', 'encoder.encoders.', 'encoder.after_norm.'))]
    for p in trainable:
        p.requires_grad_(True)
    optimizer = torch.optim.AdamW(trainable,lr=1e-5,fused=True)
    examples = [(clips[r['path']],model.labels(r['reference']).cuda()) for r in samples]
    losses = []
    for _ in range(4):
        rng.shuffle(examples)
        total = 0
        for start in range(0,len(examples),2):
            optimizer.zero_grad(set_to_none=True)
            with torch.autocast("cuda",torch.bfloat16):
                loss = f.beam.ev.ft.joint_loss(net,examples[start:start+2])
            loss.backward()
            torch.nn.utils.clip_grad_norm_(trainable,1.,error_if_nonfinite=True)
            optimizer.step()
            total += float(loss.detach())
        losses.append(round(total*2/len(samples),4))
    net.requires_grad_(False)
    return losses


def run(start, view):
    from avsr import Recognizer
    torch.set_num_threads(1)
    base, prior, index = Path('base.pth'), Path('prior.pt'), Path('few/index.json')
    if (f.paired.digest(index) != f.INDEX or f.paired.digest(base) != f.paired.BASE
            or f.paired.digest(prior) != f.paired.PUBLIC_PRIOR):
        raise ValueError("Unverified data or weights")
    os.environ['LIPSYNC_MODEL'] = str(base)
    rows = [r for r in json.loads(index.read_bytes()) if r['view']==view]
    support = f.support(rows)
    model = Recognizer(training=True)
    if start == "mixed":
        f.front.apply_updates(model.video,f.front.load_updates(prior,base))
    model.video.requires_grad_(False).eval().cuda()
    clips = f.features(model,rows)
    initial = {k:p.detach().clone() for k,p in model.video.named_parameters()
               if k.startswith(('proj_encoder.', 'encoder.encoders.', 'encoder.after_norm.'))}
    results = {}
    for role in (('check',) if view != 'tal' else ('dev','test','reserved')):
        held = sorted([r for r in rows if r['role']==role],key=lambda r:len(clips[r['path']]))
        by_path = {}
        for speaker, prompts in support.items():
            subset = [r for r in held if r['user']==speaker or speaker=='soni']
            if not subset:
                continue
            f.front.apply_updates(model.video,initial)
            losses = tune(model,clips,prompts)
            outputs = f.predict(model,clips,subset,None,6)
            by_path.update((r['path'],p) for r,p in zip(subset,outputs,strict=True))
            print(role,speaker,losses,flush=True)
        scores,costs = f.paired.metrics([r['reference'] for r in held],[by_path[r['path']] for r in held])
        results[role] = dict(scores=scores,costs=costs)
        print(role,json.dumps(scores),flush=True)
    target = Path('short-'+start+'-'+view+'.json')
    with target.with_suffix('.partial').open('x') as out:
        json.dump(results,out)
    target.with_suffix('.partial').rename(target)
    print('Complete',start,view,flush=True)


if __name__=='__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--public-data-only',action='store_true',required=True)
    cli.add_argument('start',choices=['mixed','stock'])
    cli.add_argument('view',choices=['native','smoothed','tal'])
    os.umask(0o077)
    args = cli.parse_args()
    run(args.start,args.view)
