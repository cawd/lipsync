"""Controlled visual context intervention, using only the public CUDA worker.

Change the outer 11 rows *after* normalization but before the first convolution.
This commutes with the pixel transform including across temporal padding.
No landmarks, scaling, new pixels from another frame, or extra forward pass at
deployment. All fits finish before we read any test features.
"""
import argparse
from contextlib import contextmanager
from hashlib import sha256
import os
from pathlib import Path
from time import monotonic

import torch

if __package__:
    from . import phone_generalization as phone, reader_average as study
else:
    import phone_generalization as phone
    import reader_average as study

depth, clean, session, require = study.depth, study.clean, study.session, study.require
VIEWS = ("original","edge","reflect")
BASES = ("stock","clean")
DOMAINS = ("dev","test","reserve","later")
SUPPORT = {"original":("zero","original","edge","reflect"),
           "edge":("zero","original","edge"),"reflect":("zero","original","reflect")}
ARMS = tuple(f"{fit}_{view}" for view,fits in SUPPORT.items() for fit in fits)


def design(base,domain):
    require(base in BASES and domain in DOMAINS, "Unregistered reader or public split")
    return dict(version=1,reader=base,domain=domain,
                trained=clean.prior_spec(study.CHECKPOINT,study.DATA) if base=="clean" else None,
                stock=study.transfer.stock_design()["recipe"]["base"],center=[11,77],views=list(VIEWS),
                index=phone.INDEX.get(domain,depth.cohort.INDEX),
                later=depth.cohort.INVENTORY if domain=="later" else None,
                arms=list(ARMS),order="enrollment_query",primary="edge_edge_vs_original_original",
                support=4 if domain in phone.INDEX else 24,passes=4,seed=42,beam=6,attention_rank=4,
                projection_rank=16,projection_rate=.00125,attention_rate=.00025)


def frame_view(x,mode):
    """Return a new view without modifying the original tensor."""
    require(mode in VIEWS and x.ndim==5 and x.shape[2:]==(1,88,88),"Expected grayscale video")
    if mode=="original":
        return x
    center=x[...,11:77,:]
    if mode=="edge":
        before=center[...,0:1,:].expand_as(x[...,:11,:])
        after=center[...,-1:,:].expand_as(x[...,-11:,:])
    else:
        before=center[...,1:12,:].flip(-2)
        after=center[...,-12:-1,:].flip(-2)
    return torch.cat((before,center,after),dim=-2)


@contextmanager
def boundary(video,mode):
    require(mode in VIEWS and not video.frontend._forward_pre_hooks, "Nested camera transform")
    calls=0

    def pre(_,args):
        nonlocal calls
        calls+=1
        require(len(args)==1, "Unexpected camera input")
        return (frame_view(args[0],mode),)

    hook=video.frontend.register_forward_pre_hook(pre)
    try:
        yield
        require(calls>0, "Camera intervention was skipped")
    finally:
        hook.remove()


def load_split(domain):
    if domain in phone.INDEX:
        return phone.load_stage(Path.cwd(),domain)
    fit,held=depth.cohort.reserve()
    if domain=="later":
        held=depth.cohort.blind_extra(fit+held)
    return fit,held


def partition(domain,fit,held):
    mobile=domain in phone.SIZES
    count,training,checks=phone.SIZES[domain] if mobile else (1,24,200 if domain=="reserve" else 300)
    require((len(fit),len(held))==(training,checks)
            and all(r["role"]=="fit" and r["reference"] for r in fit)
            and all(r["role"]=="check" and "reference" not in r for r in held)
            and len({r["sha256"] for r in fit+held if r["path"]})==sum(bool(r["path"]) for r in fit+held)
            and len(set(r["id"] for r in held))==checks,"Unexpected support or unsealed checks")
    def key(r):
        return r["user"] if mobile else "single"
    people=sorted(set(map(key,fit)))
    require(len(people)==count and set(people)==set(map(key,held)), "Wrong speakers")
    groups={u:([r for r in fit if key(r)==u],[r for r in held if key(r)==u]) for u in people}
    require(all(len(a)==training//count and b for a,b in groups.values()),"Wrong shots")
    return groups


def fit_view(model,rows,view):
    with boundary(model.video,view):
        if len(rows)==4:
            return clean.fit_one(model,rows,attention_only=True)["attention"]
        cache=depth.few.features(model,rows)
        data=[(cache[r["path"]],model.labels(r["reference"]).cuda(),cache[r["path"]]) for r in rows]
        return depth.fit(model,data,"attention")


def evaluate(model,recipe,held,groups,fits,seconds):
    start=monotonic()
    table={r["id"]:{"id":r["id"]} for r in held}
    for u,(_,queries) in groups.items():
        for v in VIEWS:
            weights={f"{s}_{v}":fits[u][s] for s in SUPPORT[v]}
            with boundary(model.video,v):
                outputs=depth.decode(model,queries,weights,arms=tuple(weights))
            for i,r in enumerate(queries):
                table[r["id"]].update({k:out[i] for k,out in outputs.items()})
    predictions=[table[r["id"]] for r in held]
    clean.unpack(predictions,held,keys=ARMS)
    return dict(design=recipe,device=torch.cuda.get_device_name(),fit_seconds=seconds,
                total_seconds=round(seconds+monotonic()-start,3),predictions=predictions)


def predictions(base,domain,include_reserve=False):
    require(torch.cuda.is_available(), "Use public GPU worker")
    require(not include_reserve or domain=="later", "Only reuse the same person's support")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    recipe=design(base,domain)
    fit,held=load_split(domain)
    groups=partition(domain,fit,held)
    model=study.reader(base)
    zero={depth.PROJECTION:model.video.proj_encoder.weight.detach().clone()}
    start=monotonic()
    fits={u:{"zero":zero,**{v:fit_view(model,support,v) for v in VIEWS}}
          for u,(support,_) in groups.items()}
    seconds=round(monotonic()-start,3)
    yield domain,evaluate(model,recipe,held,groups,fits,seconds)
    if include_reserve:
        again,other=load_split("reserve")
        require(again==fit,"Changed public enrollment")
        groups=partition("reserve",again,other)
        yield "reserve",evaluate(model,design(base,"reserve"),other,groups,fits,seconds)


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("--base",required=True,choices=BASES)
    cli.add_argument("--split",required=True,choices=DOMAINS)
    cli.add_argument("--include-reserve",action="store_true")
    args=cli.parse_args()
    for domain,result in predictions(args.base,args.split,args.include_reserve):
        path=Path(f"camera-{args.base}-{domain}.json")
        raw=session.encode(result)
        with path.open("xb") as f:
            f.write(raw)
        print("verified",path.name,sha256(raw).hexdigest(),flush=True)
