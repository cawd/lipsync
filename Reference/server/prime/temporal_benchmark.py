"""Blinded test of adapting the first visual kernel on the public support only.

No altered camera view in this trial. The two SoniSpeech evaluations share a
single 24-clip fit. Each mobile participant has a separate 4-clip fit. Run
the same 25 adapter matrices plus each temporal kernel independently, and
verify each frozen kernel is restored before starting the next condition.
"""
import argparse
from hashlib import sha256
import json
import math
import os
from pathlib import Path
from time import monotonic

import torch

if __package__:
    from . import camera_study as cam, temporal_gain as gain
else:
    import camera_study as cam
    import temporal_gain as gain

depth,require,session=cam.depth,cam.require,cam.session
ARMS=gain.ARMS


def design(base,domain):
    source=cam.design(base,domain)
    return dict(version=1,inputs={k:source[k] for k in
            ("reader","domain","trained","stock","index","later","support","beam")},
            protocol=gain.protocol(),view="original",primary="dynamic")


def strength(initial,moved,arm):
    """Largest absolute gain, relative to the corresponding channel basis."""
    residual=(moved-initial).float().flatten(1)
    control=gain.direction(initial,arm).float().flatten(1)
    coef=(residual*control).sum(1)/control.square().sum(1).clamp_min(1e-12)
    maximum=float(coef.abs().max())
    require(0<=maximum<=gain.LIMIT+1e-5 and (maximum==0)==(arm=="identity")
            and torch.allclose(residual,coef[:,None]*control,atol=1e-6,rtol=1e-4),
            "Kernel deviated from its prescribed direction")
    return maximum


def prepare(model,groups):
    fits,records={},{}
    original=model.video.get_parameter(gain.KERNEL).detach().clone()
    for name,(support,_) in groups.items():
        fits[name],records[name]={},{}
        for arm in ARMS:
            start=monotonic()
            packet=gain.fit(model,support,arm)
            fits[name][arm]=packet
            require(torch.equal(original,model.video.get_parameter(gain.KERNEL)), "Fit leaked into base")
            delta=strength(original,packet[gain.KERNEL],arm)
            records[name][arm]=dict(seconds=round(monotonic()-start,3),largest_gain=delta)
            print("Fitted",len(fits),arm,records[name][arm],flush=True)
    return fits,records


def evaluate(model,base,domain,fit,held,fits,trace):
    groups=cam.partition(domain,fit,held)
    require(groups.keys()==fits.keys(), "Incorrect support mapping")
    original=model.video.get_parameter(gain.KERNEL)
    table={r["id"]:dict(id=r["id"]) for r in held}
    start=monotonic()
    for user,(_,rows) in groups.items():
        for arm in ARMS:
            with gain.restore(model.video,fits[user][arm]) as qv:
                answers=depth.decode(model,rows,{arm:qv},arms=(arm,))[arm]
            require(model.video.get_parameter(gain.KERNEL) is original, "Failed to restore kernel")
            for r,choices in zip(rows,answers,strict=True):
                table[r["id"]][arm]=choices
    predictions=[table[r["id"]] for r in held]
    cam.clean.unpack(predictions,held,keys=ARMS)
    return dict(design=design(base,domain),device=torch.cuda.get_device_name(),
                trace=list(trace.values()),seconds=round(monotonic()-start,3),predictions=predictions)


def predict(base,domain):
    require(domain in ("dev","test","later") and torch.cuda.is_available(),"Use public GPU worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    fit,held=cam.load_split(domain)
    model=cam.study.reader(base)
    fits,trace=prepare(model,cam.partition(domain,fit,held))
    yield domain,evaluate(model,base,domain,fit,held,fits,trace)
    if domain=="later":
        again,other=cam.load_split("reserve")
        require(again==fit,"Different enrollment")
        yield "reserve",evaluate(model,base,"reserve",fit,other,fits,trace)


def parse(d,base,domain,rows):
    require(set(d)=={"design","device","trace","seconds","predictions"} and
            d["design"]==design(base,domain) and d["device"].startswith("NVIDIA ") and
            0<d["seconds"]<math.inf and len(d["trace"])==cam.phone.SIZES.get(domain,(1,))[0],
            "Temporal study changed")
    for person in d["trace"]:
        require(person.keys()==set(ARMS),"Missing control")
        for name,item in person.items():
            value=item["largest_gain"]
            require(0<item["seconds"]<math.inf and 0<=value<=gain.LIMIT+1e-5
                    and (value==0)==(name=="identity"),"Invalid temporal gain")
    return cam.clean.unpack(d["predictions"],rows,keys=ARMS)


def advances(scores):
    return all(scores["dynamic"]["errors"]<scores[k]["errors"]
               and scores["dynamic"]["exact"]>=scores[k]["exact"] for k in ARMS if k!="dynamic")


def score(base,domain,folder,root):
    if __package__:
        from . import camera_scores as camera
    else:
        import camera_scores as camera
    rows=camera.queries(root,domain)
    path=folder/f"temporal-{base}-{domain}.json"
    require(path.is_file() and not path.is_symlink() and path.stat().st_size<5_000_000,
            "Missing temporal output")
    raw=path.read_bytes()
    d=json.loads(raw)
    tables=parse(d,base,domain,rows)
    previous,meta=camera.parse(folder/f"camera-{base}-{domain}.json",base,domain,rows)
    require(meta["device"]==d["device"] and previous["original_original"]==tables["identity"],
            "The same 25-parameter-group control must reproduce exactly")
    refs=camera.references(root,domain,rows)
    groups=[r["user" if domain in cam.phone.SIZES else "session"] for r in rows]
    counts=[len(session.fusion.beam.ev.words(r)) for r in refs]
    require((len(rows),sum(counts))==camera.COUNTS[domain], "Different scoring key")
    scores,costs,comparisons={},{},{}
    for k,values in tables.items():
        scores[k],costs[k]=session.paired.metrics(refs,values)
    for k in ARMS:
        if k=="dynamic":
            continue
        effect=session.paired.compare(groups,counts,costs[k],costs["dynamic"])
        if domain not in cam.phone.SIZES:
            for dirn in ("hurt","improved"):
                effect["sessions_"+dirn]=effect.pop("speakers_"+dirn)
        comparisons[f"dynamic_vs_{k}"]=effect
    return dict(design=d["design"],trace=d["trace"],device=d["device"],seconds=d["seconds"],
                sha256=sha256(raw).hexdigest(),control=meta["sha256"],scores=scores,
                comparisons=comparisons,advance=advances(scores))


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("step",choices=("predict","score"))
    cli.add_argument("--base",choices=cam.BASES,required=True)
    cli.add_argument("--split",choices=cam.DOMAINS,required=True)
    cli.add_argument("--folder",type=Path,default=Path.cwd())
    cli.add_argument("--root",type=Path,default=Path("/tmp/ls5k"))
    args=cli.parse_args()
    if args.step=="predict":
        packets=predict(args.base,args.split)
    else:
        packets=[(args.split+"-scores",score(args.base,args.split,args.folder,args.root))]
    for key,packet in packets:
        raw=session.encode(packet)
        path=args.folder/f"temporal-{args.base}-{key}.json"
        with path.open("xb") as f:
            f.write(raw)
        print("verified",path.name,sha256(raw).hexdigest(),flush=True)
        if args.step=="score":
            print(args.base,args.split,packet["advance"],
                  [(k,v["errors"],v["exact"]) for k,v in packet["scores"].items()])
