"""Can a single set of weights retain both domains and reduce fit variance?

For each backbone, use the same 24 examples in each of three independent
personal fits. Average the *effective weights*, never the unidentifiable LoRA
factors. No validation-based mixture selection, hypotheses or context are
used to combine readers. Same encoder and decoder cost at inference.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path

import torch

if __package__:
    from . import clean_transfer as transfer
else:
    import clean_transfer as transfer

clean, depth, tal = transfer.clean, transfer.depth, transfer.tal
session, require = transfer.session, transfer.require
CHECKPOINT = "e23e115d7d2b6b91d08ca0125a8f0c987300a546560f26a763db257c901ef976"
DATA = "f687cb264fa2cea4dfd9c0dc7fc53702ecb899606c562ba6e0187373aad467b5"
MODELS = ("stock","midpoint","clean")
SEEDS = (42,7,77)
ARMS = tuple(f"fit{k}" for k in SEEDS)+("averaged",)


def design(name):
    require(name in MODELS, "Unknown base")
    return dict(version=1,stock=transfer.stock_design(),checkpoint=clean.prior_spec(CHECKPOINT,DATA),
                seeds=list(SEEDS),arms=list(ARMS),mix_before_fit=MODELS.index(name)/2,model=name,
                combined="mean of three folded weight tensors per parameter")


@torch.no_grad()
def combine(proposals):
    require(len(proposals)==3 and all(set(p)==clean.QV | {depth.PROJECTION} for p in proposals),
            "Expected three full fits")
    result={}
    for name,first in proposals[0].items():
        require(all(p[name].dtype==torch.float32 and p[name].shape==first.shape
                    and p[name].device==first.device for p in proposals),"Incompatible weights")
        result[name]=torch.stack([p[name] for p in proposals]).mean(0)
        require(torch.isfinite(result[name]).all(), "Invalid average")
    return result


def learn(model, support):
    from personal_study import fit
    require(len(support)==24 and all(r["role"]=="fit" for r in support),"Wrong support")
    data=depth.few.features(model,support)
    rows=depth.validate([(data[r["path"]],model.labels(r["reference"]).cuda(),
                         data[r["path"]]) for r in support])
    proposals={}
    for seed in SEEDS:
        fitted=fit(model,rows,range(24),clean.RECIPES["attention"],seed=seed,epochs=4)
        require(not any(m._forward_hooks for m in model.video.modules()),"Leaked fit")
        proposals[f"fit{seed}"]={k:v.detach().clone() for k,v in fitted.items()}
    proposals["averaged"]=combine(list(proposals.values()))
    return proposals


@torch.no_grad()
def reader(name):
    design(name)
    if name=="stock":
        return clean.day.stock()
    base=clean.load_clean(CHECKPOINT,DATA)
    if name=="midpoint":
        stock=clean.day.stock()
        original=dict(stock.video.named_parameters())
        for key,p in base.video.named_parameters():
            if key.startswith(clean.TRAINABLE):
                p.lerp_(original[key],.5)
                require(torch.isfinite(p).all(),"Invalid backbone blend")
    return base


def predict(name):
    require(torch.cuda.is_available(),"Use public CUDA inputs only")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    support,held=depth.cohort.reserve()
    later=depth.cohort.blind_extra(support+held)
    second,checks=tal.reserve()
    rows=support+held+later+second+checks
    require(len(rows)==630 and len({r["sha256"] for r in rows})==630 and
            all("reference" not in r for r in held+later+checks), "Expected blind queries")
    model=reader(name)
    one,two=learn(model,support),learn(model,second)
    return dict(design=design(name),device=torch.cuda.get_device_name(),
                reserve=depth.decode(model,held,one,arms=ARMS),
                later=depth.decode(model,later,one,arms=ARMS),
                days=depth.decode(model,checks,two,arms=ARMS))


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("--model",choices=MODELS,required=True)
    args=cli.parse_args()
    target=Path(f"averaged-{args.model}.json")
    require(not target.exists() and not target.is_symlink(),"Use a fresh target")
    result=session.encode(predict(args.model))
    with target.open("xb") as f:
        f.write(result)
    print("verified",target.name,sha256(result).hexdigest(),flush=True)
