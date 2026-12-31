"""Public TaL factorial study of pauses and CTC emission counts. No inference layers added."""
import argparse
import json
import os
from pathlib import Path
import random
from statistics import median
import time
from types import SimpleNamespace

import torch

if __package__:
    from . import frontend_study as front
else:
    import frontend_study as front

ft, paired, beam = front.ft, front.paired, front.beam
ARMS = ("control", "pause", "count", "joint")
EPOCHS = 3


def emissions(logits, lengths):
    """Expected length after repeat collapse then blank removal. Blank ID is zero."""
    p = logits.float().softmax(-1)
    active = 1-p[:,:,0]
    repeat = (p[:,1:,1:] * p[:,:-1,1:]).sum(-1)
    starts = torch.cat([active[:,:1], active[:,1:] - repeat], dim=1)
    mask = torch.arange(logits.size(1),device=logits.device)[None,:] < lengths[:,None]
    return starts.masked_fill(~mask,0.).sum(-1)


def stretch(x, rng):
    """Dwell on existing low-motion positions, preserving all transitions."""
    if len(x) < 12 or len(x) >= 375:
        return x
    changes = (x[1:]-x[:-1]).square().mean(-1)
    order = (changes[:-1]+changes[1:]).argsort()[:max(2,len(x)//8)].tolist()
    budget = min(375-len(x),round(len(x)*rng.uniform(.15,.55)))
    counts = torch.ones(len(x),dtype=torch.long)
    for _ in range(budget):
        counts[1+rng.choice(order)] += 1
    return x.repeat_interleave(counts.to(x.device),dim=0,output_size=len(x)+budget)


def objective(video,batch,count):
    if not count:
        return ft.joint_loss(video,batch)
    if video.blank != 0:
        raise ValueError("Expected zero blank ID")
    logits = []
    hook = video.ctc.ctc_lo.register_forward_hook(lambda _, args, out: logits.append(out))
    try:
        base = ft.joint_loss(video,batch)
    finally:
        hook.remove()
    device = logits[0].device
    frames = torch.tensor([len(x) for x,_ in batch],device=device)
    labels = torch.tensor([len(y) for _,y in batch],device=device)
    with torch.autocast("cuda",enabled=False):
        residual = emissions(logits[0],frames)-labels
        penalty = (residual.square()/labels).mean()
    return base+.15*penalty


def parameters(net):
    return {k:v for k,v in net.named_parameters() if k.startswith("proj_encoder.") or
            (k.startswith("encoder.encoders.") and ".conv_module." in k)}


def init():
    from avsr import Recognizer
    torch.set_num_threads(1)
    base,source = Path("base.pth"),Path("prior.pt")
    if paired.digest(source)!=paired.PUBLIC_PRIOR:
        raise ValueError("Wrong prior")
    os.environ["LIPSYNC_MODEL"] = str(base)
    model = Recognizer(training=True)
    front.apply_updates(model.video,front.load_updates(source,base))
    model.video.eval().requires_grad_(False).cuda()
    return model


def load_training(model):
    rows,sha = ft.dataset(SimpleNamespace(data=Path("train"),limit=None),model)
    if sha!=paired.TRAIN or len(rows)!=555:
        raise ValueError("Wrong public training cohort")
    rows.sort(key=lambda r:r[0])
    groups = []
    for i in range(0,len(rows),6):
        chunk = rows[i:i+6]
        normal,flip = [ft.frontend(model.video,chunk,"cuda",mirror=m) for m in (False,True)]
        groups.append([(a[:n].clone(),label.cuda(),b[:n].clone())
                       for (n,_,_,label),a,b in zip(chunk,normal,flip,strict=True)])
    return groups


def fit(model,groups,arm):
    torch.manual_seed(42)
    params = parameters(model.video)
    for p in params.values():
        p.requires_grad_(True)
    opt = torch.optim.AdamW(params.values(),lr=6e-6,fused=True)
    order = list(range(len(groups)))
    rng = random.Random(42)
    start = time.monotonic()
    for epoch in range(1,EPOCHS+1):
        rng.shuffle(order)
        summed = changed = 0
        for index in order:
            batch = []
            for j,(a,y,b) in enumerate(groups[index]):
                gen = random.Random(epoch*10000+index*6+j)
                x = a if gen.random()<.5 else b
                if arm in ("pause","joint") and gen.random()<.5:
                    x = stretch(x,gen)
                    changed += int(len(x)!=len(a))
                batch.append((x,y))
            opt.zero_grad(set_to_none=True)
            with torch.autocast("cuda",dtype=torch.bfloat16):
                loss = objective(model.video,batch,arm in ("count","joint"))
            loss.backward()
            torch.nn.utils.clip_grad_norm_(params.values(),1.,error_if_nonfinite=True)
            opt.step()
            summed += float(loss.detach())*len(batch)
        front.log("epoch",arm=arm,epoch=epoch,loss=summed/555,changed=changed,seconds=time.monotonic()-start)
    model.video.requires_grad_(False)
    with ft.atomic_writer(Path(arm+".pt")) as f:
        torch.save(dict(prior=paired.PUBLIC_PRIOR,train=paired.TRAIN,arm=arm,
                        weights={k:v.detach().cpu() for k,v in params.items()}),f)


def select(metrics):
    if set(metrics)!={"prior",*ARMS} or any(
            (s["clips"],s["words"])!=(97,761) for s in metrics.values()):
        raise ValueError("Incomplete validation")
    base = metrics["prior"]
    if (base["errors"],base["exact"])!=(435,5):
        raise ValueError("Invalid baseline")
    eligible = [a for a in ARMS if metrics[a]["exact"]>=5 and metrics[a]["errors"]<435]
    return min(eligible,key=lambda a:(metrics[a]["errors"],-metrics[a]["exact"],a),default=None)


def train(arms):
    model = init()
    groups = load_training(model)
    initial = {k:v.detach().clone() for k,v in parameters(model.video).items()}
    for arm in arms:
        front.apply_updates(model.video,initial)
        if arm!="prior":
            fit(model,groups,arm)
        stats,costs,users,words = front.measure(model,arm)
        write(arm,dict(stats=stats,costs=costs,users=users,words=words,
                       digest=paired.digest(Path(arm+".pt")) if arm!="prior" else paired.PUBLIC_PRIOR))


def write(name,value):
    with ft.atomic_writer(Path(name+".json")) as f:
        f.write(json.dumps(value).encode())


def restore(model,arm,sha):
    source = Path(arm+".pt")
    if arm not in ARMS or paired.digest(source)!=sha:
        raise ValueError("Checkpoint changed")
    packet = torch.load(source,map_location="cpu",weights_only=True)
    if (packet["prior"],packet["train"],packet["arm"])!=(paired.PUBLIC_PRIOR,paired.TRAIN,arm):
        raise ValueError("Wrong checkpoint")
    if set(packet["weights"])!=set(parameters(model.video)):
        raise ValueError("Unexpected model parameters")
    front.apply_updates(model.video,packet["weights"])


@torch.inference_mode()
def benchmark(base,trial):
    # Batch one, decoded from resident normalized video, alternating order.
    entries,sha = ft.dataset(SimpleNamespace(data=Path("dev"),limit=None),base)
    if sha!=paired.SPLIT:
        raise ValueError("Wrong speed cohort")
    entries.sort(key=lambda r:r[0])
    selected = [entries[i] for i in range(2,97,4)]
    measurements = []
    for idx,(n,path,digest,_) in enumerate([selected[0],*selected]):
        data = path.read_bytes()
        if ft.hashlib.sha256(data).digest()!=digest:
            raise ValueError("Bad timing sample")
        x = torch.frombuffer(bytearray(data),dtype=torch.uint8).reshape(1,n,1,88,88)
        x = (x.cuda().float()/255-.421)/.165
        times = [[],[]]
        for j in ((0,1,1,0) if idx%2 else (1,0,0,1)):
            model = (base,trial)[j]
            torch.cuda.synchronize()
            start = time.perf_counter()
            features = model.video.frontend(x)
            beam.predict(model,[([(features[0],None)],[])],6)
            torch.cuda.synchronize()
            times[j].append((time.perf_counter()-start)*1000)
        if idx:
            measurements.append([n,*map(median,times)])
    return dict(device=torch.cuda.get_device_name(),observations=measurements,
                prior_ms=median(a for n,a,b in measurements),trial_ms=median(b for n,a,b in measurements),
                paired_ms=median(b-a for n,a,b in measurements))


def verify():
    reports = {key:json.loads(Path(key+".json").read_bytes()) for key in ["prior",*ARMS]}
    base = reports["prior"]
    if any((r["words"],r["users"])!=(base["words"],base["users"]) for r in reports.values()):
        raise ValueError("Mismatched development data")
    scores = {k:r["stats"] for k,r in reports.items()}
    winner = select(scores)
    # Always run the preregistered joint challenger if no arm qualifies, for diagnosis only.
    trial = winner or "joint"
    pairs = {a+"-"+b:paired.compare(base["users"],base["words"],reports[b]["costs"],reports[a]["costs"])
             for a,b in [(x,"prior") for x in ARMS]+[("joint","control"),("pause","control"),("count","control")]}
    sha = reports[trial]["digest"]
    decision = dict(winner=winner,trial=trial,digest=sha,scores=scores,paired=pairs)
    write("decision",decision)
    front.log("decision",winner=winner,trial=trial)
    first,second = init(),init()
    restore(second,trial,sha)
    left,a,ids,counts = front.measure(first,"prior","test")
    right,b,ids2,counts2 = front.measure(second,trial,"test")
    if ids!=ids2 or counts!=counts2 or (left["words"],left["errors"],left["exact"])!=(812,560,0):
        raise ValueError("Invalid test pair")
    write("regression",dict(prior=left,trial=right,paired=paired.compare(ids,counts,a,b)))
    timings = benchmark(first,second)
    write("speed",timings)
    front.log("done",prior=timings["prior_ms"],trial=timings["trial_ms"])


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("job",choices=["a","b","verify"])
    args=cli.parse_args()
    os.umask(0o077)
    if args.job=="verify":
        verify()
    else:
        train(["prior","control","pause"] if args.job=="a" else ["count","joint"])
