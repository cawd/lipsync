"""Does a longer attention fit transfer to unseen sentences?

Use stock only, same 24 clips, same reader, same starting seeds. Compare
4 passes against 12 and 12 with a reversed view and short time masks.
The 4-pass control uses the already archived predictions for exactly this
seed. Never concatenate different random starts into a larger test set.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import torch

if __package__:
    from . import repeat_depth as replication
else:
    import repeat_depth as replication

days, depth, session, tal, require = (replication.days, replication.depth, replication.session,
                                      replication.tal, replication.require)
SEEDS = (42,7,77)
ARMS = ("long","augmented")
CONTROL = {
    "depth-stock.json": "8ace10065ae51553da33a1bf990499ac2a45939f705e641e48e90a22502a4d20",
    "days-predictions.json": "a153c0124a05f6ff76c763a796b17e7de90bf20a69099734a04296ff55c045ae",
    "repeat-7.json": "a0d4286defd560d2d7905ddf742c9b6f6145b439f8e382c525a50b0457bff549",
    "repeat-77.json": "d8067ed7ed9c87cd33074cbad4b77ff2fa9acdcb02f93f6ee2a1eafa059066f8",
}


def design(seed):
    require(seed in SEEDS,"Unknown seed")
    return dict(version=1,seed=seed,base=days.protocol()["base"],support=24,epochs=12,
                augmentation="horizontal_mirror_and_time_mask",rate=.00125,rank=16,
                attention_rate=.00025,attention_rank=4,blocks=12,days=tal.INDEX,
                index=depth.cohort.INDEX,continued=depth.cohort.INVENTORY,arms=list(ARMS))


def paired_views(model, rows):
    clips = depth.few.features(model,rows)
    records = sorted([(r["frames"],Path(r["path"]),bytes.fromhex(r["sha256"]),None)
                      for r in rows], key=lambda x:x[0])
    mirrored = {}
    for i in range(0,len(records),6):
        block = records[i:i+6]
        xs = depth.ft.frontend(model.video,block,"cuda",mirror=True)
        for x,(n,p,_,_) in zip(xs,block,strict=True):
            mirrored[str(p)] = x[:n].clone()
    return depth.validate([(clips[r["path"]], model.labels(r["reference"]).cuda(),
                            mirrored[r["path"]]) for r in rows])


def learn(model, rows, seed):
    from personal_study import fit
    data = paired_views(model, rows)
    proposals = {}
    for name in ARMS:
        recipe = (name,.00125,name=="augmented",tuple(range(12)),16)
        proposals[name] = fit(model,data,range(24),recipe,seed=seed,epochs=12)
        require(len(proposals[name])==25 and not any(m._forward_hooks for m in model.video.modules()),
                "Unrestored fit")
    return proposals


def predict(seed, *, training=learn, arms=ARMS, protocol=design):
    require(torch.cuda.is_available(),"Use remote GPU")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    support, held = depth.cohort.reserve()
    extra = depth.cohort.blind_extra(support+held)
    other, checks = tal.reserve()
    model = days.stock()
    primary = training(model,support,seed)
    secondary = training(model,other,seed)
    return dict(protocol=protocol(seed),reserve=depth.decode(model,held,primary,arms=arms),
                later=depth.decode(model,extra,primary,arms=arms),days=depth.decode(model,checks,secondary,arms=arms))


def compare(seed,folder,first,later,second,*,arms=ARMS,protocol=design,prefix="dose",controls=None):
    def load(name):
        return session.read((controls or folder)/name,CONTROL[name])
    if seed==42:
        original = load("depth-stock.json")
        base = dict(reserve=original["predictions"],later=original["extra"],
                    days=load("days-predictions.json")["predictions"])
    else:
        base = load(f"repeat-{seed}.json")
        require(base["protocol"]==replication.design(seed),"Incorrect control")
    raw = (folder/f"{prefix}-{seed}.json").read_bytes()
    packet = json.loads(raw)
    require(set(packet)=={"protocol",*replication.GROUPS} and packet["protocol"]==protocol(seed),"Incorrect design")
    _, held = session.split(session.read(first/"index.json",depth.cohort.INDEX))
    _, checks = tal.split(session.read(second/"index.json",tal.INDEX))
    extra = depth.cohort.extra_rows(later)
    keys = ("short_fit",*arms)
    for group,rows in (("reserve",held),("later",extra),("days",checks)):
        session.validate(packet[group],rows,keys=arms)
        packet[group]["short_fit"] = base[group]["attention"]
        session.validate(packet[group],rows,keys=keys)
    refs, short = session.reference_sets(first,held)
    labels = session.read(later/"manifest.json",depth.cohort.MANIFEST)[-300:]
    require([r["id"] for r in labels]==[r["id"] for r in extra],"Mismatched later cohort")
    contrasts = [(k,keys[0]) for k in arms]
    return dict(protocol=protocol(seed), predictions_sha256=sha256(raw).hexdigest(),
                reserve=session.summarize(held,refs,packet["reserve"],range(len(held)),keys=keys,contrasts=contrasts),
                reserve_short=session.summarize(held,refs,packet["reserve"],short,keys=keys,contrasts=contrasts),
                later=depth.panel(extra,[r["reference"] for r in labels],packet["later"],range(len(extra)),arms=keys),
                days=tal.metrics(second,packet["days"],keys=keys,contrasts=contrasts))


if __name__ == "__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    modes=cli.add_subparsers(dest="step",required=True)
    modes.add_parser("predict").add_argument("seed",type=int,choices=SEEDS)
    local=modes.add_parser("score")
    for k in ("folder","reserve","continued","second","output"):
        local.add_argument("--"+k,type=Path,required=True)
    args=cli.parse_args()
    if args.step=="predict":
        result = predict(args.seed)
        target = Path(f"dose-{args.seed}.json")
    else:
        target = args.output
        result = {str(k):compare(k,args.folder,args.reserve,args.continued,args.second) for k in SEEDS}
    encoded = session.encode(result)
    with target.open("xb") as f:
        f.write(encoded)
    print(args.step,"verified",sha256(encoded).hexdigest(),flush=True)
