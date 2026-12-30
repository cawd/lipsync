"""Two new random starts for the all-layer attention result, stock reader only.

Worker folders are the same as speaker_depth and day_transfer. Launch predict
7 and predict 77 concurrently, with the reviewed public packets already staged.
Scoring requires the original crops and labels. Never average duplicated clips
into a larger apparent evaluation or select a winning seed.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import time
import torch

if __package__:
    from . import day_transfer as days
else:
    import day_transfer as days

depth, tal, session, require = days.depth, days.tal, days.session, days.require
SEEDS = (7,77)
ARMS = ("projection","attention")
GROUPS = ("reserve","later","days")


def design(seed):
    require(seed in SEEDS,"Unknown replica")
    return dict(version=1, seed=seed, source=depth.protocol("stock")["base"],
                arms=list(ARMS), groups=list(GROUPS), index=depth.cohort.INDEX,
                extra=depth.cohort.INVENTORY, days=tal.INDEX, baseline="projection",
                epochs=4, rank=16, rate=.00125, attention_rank=4, attention_rate=.00025)


def learn(model, support, seed):
    from personal_study import fit
    design(seed)
    features = depth.few.features(model,support)
    rows = depth.validate([(features[r["path"]], model.labels(r["reference"]).cuda(),
                            features[r["path"]]) for r in support])
    proposals = {}
    start = time.monotonic()
    for name in ARMS:
        recipe = (name,.00125,False,() if name=="projection" else tuple(range(12)),16)
        proposals[name] = fit(model,rows,range(depth.SUPPORT),recipe,seed=seed)
        require(len(proposals[name]) == (1 if name=="projection" else 25)
                and not any(m._forward_hooks for m in model.video.modules()),"Incomplete or leaked fit")
    print("two fits", round(time.monotonic()-start,3),flush=True)
    return proposals


def predict(seed):
    require(torch.cuda.is_available(),"Use the remote public CUDA worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    support, held = depth.cohort.reserve()
    extra = depth.cohort.blind_extra(support + held)
    enrollment, checks = tal.reserve()
    model = days.stock()
    first = learn(model,support,seed)
    second = learn(model,enrollment,seed)
    return dict(protocol=design(seed),reserve=depth.decode(model,held,first,arms=ARMS),
                later=depth.decode(model,extra,first,arms=ARMS),days=depth.decode(model,checks,second,arms=ARMS))


def score(seed, folder, reserve, continued, second):
    _, held = session.split(session.read(reserve/"index.json",depth.cohort.INDEX))
    later = depth.cohort.extra_rows(continued)
    raw = (folder/f"repeat-{seed}.json").read_bytes()
    packet = json.loads(raw)
    require(set(packet)=={"protocol",*GROUPS} and packet["protocol"]==design(seed),"Wrong repeat source")
    for kind,rows in (("reserve",held),("later",later)):
        session.validate(packet[kind],rows,keys=ARMS)
    refs,short = session.reference_sets(reserve,held)
    extra = session.read(continued/"manifest.json",depth.cohort.MANIFEST)[-300:]
    require([r["id"] for r in extra]==[r["id"] for r in later],"Wrong later clips")
    labels = [r["reference"] for r in extra]
    contrasts = [("attention","projection")]
    return dict(protocol=design(seed),predictions_sha256=sha256(raw).hexdigest(),
                reserve=session.summarize(held,refs,packet["reserve"],range(len(held)),keys=ARMS,contrasts=contrasts),
                reserve_short=session.summarize(held,refs,packet["reserve"],short,keys=ARMS,contrasts=contrasts),
                later=depth.panel(later,labels,packet["later"],range(len(later)),arms=ARMS),
                days=tal.metrics(second,packet["days"],keys=ARMS,contrasts=contrasts))


if __name__ == "__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    modes=cli.add_subparsers(dest="step",required=True)
    modes.add_parser("predict").add_argument("seed",type=int,choices=SEEDS)
    local=modes.add_parser("score")
    for k in ["folder","reserve","continued","second","output"]:
        local.add_argument("--"+k,type=Path,required=True)
    args=cli.parse_args()
    if args.step=="predict":
        result = predict(args.seed)
        target = Path(f"repeat-{args.seed}.json")
    else:
        target = args.output
        result = {str(seed):score(seed,args.folder,args.reserve,args.continued,args.second) for seed in SEEDS}
    encoded = session.encode(result)
    with target.open("xb") as f:
        f.write(encoded)
    print(args.step,"verified",sha256(encoded).hexdigest(),flush=True)
