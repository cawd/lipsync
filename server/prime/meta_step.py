"""Learn a one-step enrollment rule on public speakers, never on evaluation speakers."""
import argparse
from collections import defaultdict
import json
import os
from pathlib import Path
import random
from types import SimpleNamespace

import torch

if __package__:
    from . import fewshot_study as f
else:
    import fewshot_study as f

ft = f.beam.ev.ft


def episodes(buckets, rng):
    speakers = sorted(buckets)
    rng.shuffle(speakers)
    for user in speakers:
        examples = rng.sample(buckets[user], 8)
        yield examples[:4], examples[4:]


def train_data(model):
    rows,digest = ft.dataset(SimpleNamespace(data=Path('train'),limit=None),model)
    if digest != f.paired.TRAIN or len(rows)!=555:
        raise ValueError('Unknown source')
    buckets = defaultdict(list)
    rows.sort(key=lambda r:r[0])
    with torch.no_grad():
        for i in range(0,len(rows),6):
            chunk = rows[i:i+6]
            xs = ft.frontend(model.video, chunk, 'cuda')
            for x,(n,path,_,label) in zip(xs,chunk,strict=True):
                buckets[f.paired.speaker(path.stem)].append((x[:n].clone(),label.cuda()))
    if len(buckets)!=58 or min(map(len,buckets.values())) < 8:
        raise ValueError('Missing speaker')
    return buckets


def gradient(net, weight, samples):
    loss = ft.joint_loss(net, samples)
    grad, = torch.autograd.grad(loss,weight)
    return grad,loss.detach()


def learn(net, buckets, weight, original):
    # The support gradient is independent of the step size. Differentiate the
    # query loss w.r.t. the bounded, factorized step size via the chain rule.
    rng = random.Random(42)
    row = torch.zeros((len(weight),1),device='cuda',requires_grad=True)
    col = torch.zeros((1,weight.shape[1]),device='cuda',requires_grad=True)
    opt = torch.optim.Adam([row,col],lr=.025)
    for epoch in range(5):
        losses = []
        for support,query in episodes(buckets,rng):
            with torch.no_grad():
                weight.copy_(original)
            grad,_ = gradient(net,weight,support)
            delta = -.0032*torch.sigmoid(row+col)*grad.sign()
            with torch.no_grad():
                weight.copy_(original+delta)
            outer,loss = gradient(net,weight,query)
            opt.zero_grad(set_to_none=True)
            delta.backward(outer)
            torch.nn.utils.clip_grad_norm_([row,col],1.,error_if_nonfinite=True)
            opt.step()
            losses.append(float(loss))
        print(epoch+1, sum(losses)/len(losses),flush=True)
    with torch.no_grad():
        weight.copy_(original)
        return .0032*torch.sigmoid(row+col)


def run():
    from avsr import Recognizer
    torch.set_num_threads(1)
    torch.manual_seed(42)
    index,base,prior = map(Path,['few/index.json','base.pth','prior.pt'])
    if f.paired.digest(index)!=f.INDEX or f.paired.digest(prior)!=f.paired.PUBLIC_PRIOR:
        raise ValueError("Unknown public evaluation or prior")
    os.environ['LIPSYNC_MODEL'] = str(base)
    model = Recognizer(training=True)
    net = model.video.requires_grad_(False).eval().cuda()
    f.front.apply_updates(net, f.front.load_updates(prior,base))
    buckets = train_data(model)
    rows = [r for r in json.loads(index.read_bytes()) if r['view']=='tal']
    enrollment = f.support(rows)
    if len(enrollment)!=24 or set(enrollment) & set(buckets):
        raise ValueError('Speaker leakage')
    weight = net.proj_encoder.weight.requires_grad_(True)
    original = weight.detach().clone()
    step = learn(net,buckets,weight,original)
    print('mean step',float(step.mean()),flush=True)
    clips = f.features(model,rows)
    arms = dict(fixed={},learned={})
    for user,samples in enrollment.items():
        batch = [(clips[r['path']],model.labels(r['reference']).cuda()) for r in samples]
        grad,_ = gradient(net,weight,batch)
        arms['fixed'][user] = original - .0016*grad.sign()
        arms['learned'][user] = original - step*grad.sign()
    results = {}
    for role in ('dev','test','reserved'):
        held = sorted([r for r in rows if r['role']==role],key=lambda r:len(clips[r['path']]))
        stats,costs = {},{}
        for key,weights in arms.items():
            answers = f.predict(model,clips,held,weights,6)
            stats[key],costs[key] = f.paired.metrics([r['reference'] for r in held],answers)
            print(role,key,json.dumps(stats[key]),flush=True)
        results[role] = dict(scores=stats,costs=costs)
    with Path('meta.partial').open('x') as out:
        json.dump(results,out)
    Path('meta.partial').rename('meta.json')
    print('Complete meta',flush=True)


if __name__=='__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--public-data-only',action='store_true',required=True)
    cli.parse_args()
    os.umask(0o077)
    run()
