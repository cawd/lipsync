"""Can four passes through disjoint TaL80 clips improve 24-example personalization?

Freeze clean_prior and this recipe before looking at the checks. The two
SoniSpeech checks are sessions of the same person. TaL1 is a second speaker.
All training support labels are public. No held references on the worker.
Use scores from the frozen stock packet, identical support order and prompt
split, and fresh inference for the clean backbone. The other-person control
also changes prompts and capture setup. Never recommend this fit for the Mac
from these two people alone.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path

import torch

if __package__:
    from . import clean_panel as clean, attention_dose as dose
else:
    import clean_panel as clean
    import attention_dose as dose

depth, session, tal, require = dose.depth, dose.session, dose.tal, dose.require
KEYS = ("zero", "four", "four_repeated", "projection", "attention", "other_attention")
ARM = ("stock", *KEYS)
CONTRASTS = (("attention","stock"), ("attention","projection"), ("attention","other_attention"),
             ("four","zero"), ("four_repeated","four"), ("attention","four"),
             ("attention","four_repeated"), ("attention","zero"), ("projection","zero"),
             ("other_attention","zero"))
GROUPS = ("reserve", "later", "days")


def design(checkpoint, data, *, balanced=False):
    base = depth.protocol("stock")
    require(base["support"]==24 and base["passes"]==4 and base["beam"]==6
            and base["seed"]==42, "Changed reference study")
    return dict(version=2, recipe=base, days=tal.INDEX, prior=clean.prior_spec(checkpoint, data, balanced=balanced),
                four="first four examples, independent features", four_steps=[16,96],
                groups=list(GROUPS), arms=list(KEYS), controls={name:pin for name,pin in
                dose.CONTROL.items() if name in ("depth-stock.json","days-predictions.json")})


def mini(model, first):
    """Four new examples versus a matched update budget. No other pixels in the batch."""
    from personal_study import fit as update
    require(len(first)==4 and len({r["session"] for r in first})>=2, "Expected multiple sessions")
    clips = depth.few.features(model, first)
    examples = [(clips[r["path"]],model.labels(r["reference"]).to(clips[r["path"]].device),
                 clips[r["path"]]) for r in first]
    recipe = clean.RECIPES["attention"]
    return {name:update(model, examples, range(4), recipe, seed=42, epochs=epochs)
            for name,epochs in (("four",4),("four_repeated",24))}


def fit(model, support):
    require(len(support)==24 and all(row["role"]=="fit" for row in support),
            "Use only the 24 support clips")
    initial = model.video.proj_encoder.weight.detach().clone()
    weights = {"zero":{depth.PROJECTION:initial},**mini(model,support[:4])}
    require(torch.equal(initial, model.video.proj_encoder.weight) and
            all(set(weights[name])==clean.QV | {depth.PROJECTION} for name in ("four","four_repeated")),
            "Incomplete four-clip fit")
    data = depth.few.features(model,support)
    examples = depth.validate([(data[r["path"]], model.labels(r["reference"]).cuda(),
                                data[r["path"]]) for r in support])
    for arm in ("projection","attention"):
        weights[arm] = depth.fit(model,examples,arm)
        require(torch.equal(initial,model.video.proj_encoder.weight),"Fit changed initial state")
    return weights


def cross(first, second):
    require(all(set(w)==set(KEYS[:-1]) for w in (first,second)) and
            first["attention"] is not second["attention"], "Expected distinct donor fits")
    return dict(first,other_attention=second["attention"]),dict(second,other_attention=first["attention"])


def predict(checkpoint,data,path, *, balanced=False):
    require(torch.cuda.is_available(),"Public GPU worker only")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    design_id = design(checkpoint,data,balanced=balanced)
    support, held = depth.cohort.reserve()
    extra = depth.cohort.blind_extra(support+held)
    second, checks = tal.reserve()
    rows = support+held+extra+second+checks
    require(len(rows)==630 and len({r["sha256"] for r in rows})==len(rows) and
            all("reference" not in r for r in held+extra+checks),"Overlapping or labeled query")
    model = clean.load_clean(checkpoint,data,path,balanced=balanced)
    one,two = cross(fit(model,support),fit(model,second))
    # All fits and the donor pair are finalized before inference.
    return dict(design=design_id,
                reserve=depth.decode(model,held,one,arms=KEYS),
                later=depth.decode(model,extra,one,arms=KEYS),
                days=depth.decode(model,checks,two,arms=KEYS))


def stock_design():
    return dict(version=1, recipe=depth.protocol("stock"), days=tal.INDEX,
                groups=list(GROUPS), arms=["attention"], reader="stock")


def rerun_stock():
    """Repeat the full-strength control when hardware changes between studies."""
    require(torch.cuda.is_available(), "Use the public GPU worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    support, held = depth.cohort.reserve()
    extra = depth.cohort.blind_extra(support+held)
    second, checks = tal.reserve()
    rows = support+held+extra+second+checks
    require(len(rows)==630 and len({r["sha256"] for r in rows})==len(rows)
            and all("reference" not in r for r in held+extra+checks),"Overlapping or labeled query")
    model = clean.day.stock()
    def own(enrolment):
        x = depth.few.features(model,enrolment)
        examples = [(x[r["path"]],model.labels(r["reference"]).to(x[r["path"]].device),
                     x[r["path"]]) for r in enrolment]
        return {"attention":depth.fit(model,examples,"attention")}
    one,two = own(support), own(second)
    return dict(design=stock_design(),device=torch.cuda.get_device_name(),
                reserve=depth.decode(model,held,one,arms=("attention",)),
                later=depth.decode(model,extra,one,arms=("attention",)),
                days=depth.decode(model,checks,two,arms=("attention",)))


def override_baseline(file, reference, groups):
    require(file.is_file() and not file.is_symlink() and file.stat().st_size<8_000_000,
            "Expected matched public GPU control")
    raw=file.read_bytes()
    value=json.loads(raw)
    require(set(value)=={"design","device",*GROUPS} and value["design"]==stock_design()
            and isinstance(value["device"],str) and value["device"].startswith("NVIDIA "),
            "Mismatched stock protocol")
    differences={}
    for name,rows in zip(GROUPS, groups, strict=True):
        session.validate(value[name], rows, keys=("attention",))
        differences[name]=sum(x[0]!=y[0] for x,y in zip(
            value[name]["attention"],reference[name]["attention"],strict=True))
    return value,dict(sha256=sha256(raw).hexdigest(),device=value["device"],changed_first_choices=differences)


def score(checkpoint, data, path, root, later, days, controls, *, balanced=False, matched=None):
    protocol = design(checkpoint,data,balanced=balanced)
    raw = path.read_bytes()
    packet = json.loads(raw)
    require(set(packet)=={"design",*GROUPS} and packet["design"]==protocol,
            "Changed prediction provenance")
    stock = {name:session.read(controls/name,pin) for name,pin in protocol["controls"].items()}
    first = stock["depth-stock.json"]
    baseline = {"reserve":first["predictions"],"later":first["extra"],
                "days":stock["days-predictions.json"]["predictions"]}
    _, held = session.split(session.read(root/"index.json",depth.cohort.INDEX))
    _, second = tal.split(session.read(days/"index.json",tal.INDEX))
    extra = depth.cohort.extra_rows(later)
    source = None
    if matched is not None:
        baseline,source = override_baseline(matched,baseline,(held,extra,second))
    for name,rows in zip(GROUPS,(held,extra,second),strict=True):
        session.validate(packet[name],rows,keys=KEYS)
        packet[name]["stock"]=baseline[name]["attention"]
        session.validate(packet[name],rows,keys=ARM)
    refs, short = session.reference_sets(root,held)
    labels = session.read(later/"manifest.json",depth.cohort.MANIFEST)[-300:]
    require([r["id"] for r in labels]==[r["id"] for r in extra], "Changed later cohort")
    text = [r["reference"] for r in labels]
    small = [i for i,s in enumerate(text) if 5<=len(session.fusion.beam.ev.words(s))<=8]
    require(len(held)==200 and len(extra)==300 and len(small)==163 and len(second)==82,
            "Unexpected counts")
    results = dict(design=protocol, primary="attention_vs_stock", selection=False,
                   source=sha256(raw).hexdigest())
    if source:
        results["matched_stock"]=source
    for name,subset in (("reserve",range(len(held))),("reserve_short",short)):
        results[name]=session.summarize(held,refs,packet["reserve"],subset,keys=ARM,contrasts=CONTRASTS)
    for name,subset in (("later",range(300)),("later_short",small)):
        results[name]=depth.panel(extra,text,packet["later"],subset,arms=ARM)
    results["days"]=tal.metrics(days,packet["days"],keys=ARM,contrasts=CONTRASTS)
    results["consistent"] = all(p["scores"]["attention"]["errors"]<p["scores"]["stock"]["errors"]
            and p["scores"]["attention"]["exact"]>=p["scores"]["stock"]["exact"] for p in
            (results["reserve"],results["later"],results["days"]["all"]))
    return results


if __name__=="__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("step",choices=("predict","score","stock"))
    cli.add_argument("--balanced",action="store_true")
    cli.add_argument("--checkpoint-sha256")
    cli.add_argument("--dataset-sha256")
    cli.add_argument("--matched",type=Path)
    cli.add_argument("--output",type=Path,required=True)
    cli.add_argument("--checkpoint",type=Path,default=clean.CHECKPOINT)
    cli.add_argument("--predictions",type=Path)
    cli.add_argument("--public-root",type=Path,default=Path("/tmp/ls5k"))
    args = cli.parse_args()
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a fresh result")
    root = args.public_root
    require((args.step=="stock") or (args.checkpoint_sha256 and args.dataset_sha256),
            "Expected checkpoint and corpus digests")
    require(args.matched is None or args.step=="score", "Matched results belong only in local scoring")
    if args.step=="stock":
        require(not (args.balanced or args.dataset_sha256 or args.checkpoint_sha256), "Stock only")
        result=rerun_stock()
    elif args.step=="predict":
        result=predict(args.checkpoint_sha256,args.dataset_sha256,args.checkpoint,balanced=args.balanced)
    else:
        require(args.predictions and args.predictions.is_file() and not args.predictions.is_symlink(),
                "Missing predictions")
        result=score(args.checkpoint_sha256,args.dataset_sha256,args.predictions,root/"reserve",
                     root/"frontier/conversation-mix/continued",root/"tal-sessions",root/"frontier/speaker-depth",
                     balanced=args.balanced,matched=args.matched)
    raw=session.encode(result)
    with args.output.open("xb") as out:
        out.write(raw)
    print("verified",args.output.name,sha256(raw).hexdigest(),flush=True)
