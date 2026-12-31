"""Public-only timing normalization, deeper enrollment and specialist controls."""
import argparse
import json
import os
from pathlib import Path

import torch
import torch.nn.functional as F
if __package__:
    from . import fewshot_study as f
else:
    import fewshot_study as f

SPECIALIST = "8dbe2ba644ad3e8924a6cf8de0bfc98b4ee41e289ed6849cd0a3e95c6eac688b"


def duration_scale(frames, words):
    """Calibrate on known enrollment text only. Leave ordinary speeds untouched."""
    if frames <= 0 or words <= 0:
        raise ValueError("Missing enrollment")
    ratio = 17 * words / frames
    return 1. if ratio >= .87 else max(.63, ratio)


@torch.no_grad()
def retime(video, row, ratio):
    pixels = Path(row['path']).read_bytes()
    x = torch.frombuffer(bytearray(pixels), dtype=torch.uint8).view(-1, 88, 88)
    n = max(5, round(len(x)*ratio))
    frames = (x.cuda().float() / 255 - .421) / .165
    # Interpolate time only, ahead of the first spatiotemporal convolution.
    changed = F.interpolate(frames.flatten(1).T[None], size=n, mode='linear', align_corners=False)
    return video.frontend(changed[0].T.reshape(1,n,1,88,88).contiguous())[0]


def evaluate(model, rows, task):
    clips = f.features(model, rows)
    group = f.support(rows)
    altered = dict(clips)
    if task == 'tempo':
        scale = {u:duration_scale(sum(len(clips[r['path']]) for r in supports),
                                  sum(len(f.beam.ev.words(r['reference'])) for r in supports))
                 for u,supports in group.items()}
        for r in rows:
            if r['role'] != 'fit' and scale[r['user']] < 1:
                altered[r['path']] = retime(model.video,r,scale[r['user']])
    else:
        supports = group['soni']
        if task == 'deeper':
            from personal_study import fit
            training = []
            for r in supports:
                x = clips[r['path']]
                training.append((x, model.labels(r['reference']).cuda(), x))
            changes = fit(model, training, range(12), ("depth", .00125, False, (0,1,4,5), 16))
            f.front.apply_updates(model.video, changes)
            # This is the last view in this job. Each fit starts fresh.
        elif task == 'adapt':
            weight = f.learn(model,clips,supports)
            with torch.no_grad():
                model.video.proj_encoder.weight.copy_(weight)
    results = {}
    for role in (('dev','test','reserved') if task == 'tempo' else ('check',)):
        held = sorted([r for r in rows if r['role'] == role],key=lambda r:len(clips[r['path']]))
        refs = [r['reference'] for r in held]
        stats, costs = {}, {}
        for width in (6, 24):
            answers = f.predict(model,clips,held,None,width)
            key = 'raw'+str(width)
            stats[key], costs[key] = f.paired.metrics(refs,answers)
            print(role,key,json.dumps(stats[key]),flush=True)
            if task == 'tempo':
                subset = [i for i,r in enumerate(held) if scale[r['user']] < 1]
                preds = f.predict(model,altered,[held[i] for i in subset],None,width)
                for i, paths in zip(subset,preds,strict=True):
                    answers[i] = paths
                key = 'tempo'+str(width)
                stats[key], costs[key] = f.paired.metrics(refs,answers)
                print(role,key,len(subset),json.dumps(stats[key]),flush=True)
        paired = {k:f.paired.compare([r['user'] for r in held],
                                     [len(f.beam.ev.words(r)) for r in refs],costs['raw6'],costs[k])
                  for k in costs if k != 'raw6'}
        results[role] = dict(scores=stats,paired=paired,costs=costs)
    return results


def run(task):
    from avsr import Recognizer
    torch.set_num_threads(1)
    base, index = Path('base.pth'), Path('few/index.json')
    source, digest = (('specialist.pt', SPECIALIST) if task=='specialist'
                      else ('prior.pt', f.paired.PUBLIC_PRIOR))
    if (f.paired.digest(index) != f.INDEX or f.paired.digest(base) != f.paired.BASE
            or f.paired.digest(Path(source)) != digest):
        raise ValueError("Unverified data or weights")
    os.environ['LIPSYNC_MODEL'] = str(base)
    rows = json.loads(index.read_bytes())
    result = {}
    for view in (('tal',) if task=='tempo' else ('native','smoothed') if task=='specialist' else ('smoothed',)):
        model = Recognizer(training=True)
        f.front.apply_updates(model.video, f.front.load_updates(Path(source),base))
        model.video.requires_grad_(False).eval().cuda()
        print(task,view,flush=True)
        result[view] = evaluate(model, [r for r in rows if r['view']==view], task)
        del model
    target = Path(task+'.json')
    with target.with_suffix('.partial').open('x') as out:
        json.dump(result,out)
    target.with_suffix('.partial').rename(target)
    print('Complete',task,flush=True)


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--public-data-only',action='store_true',required=True)
    cli.add_argument('task',choices=['tempo','adapt','deeper','specialist'])
    os.umask(0o077)
    run(cli.parse_args().task)
