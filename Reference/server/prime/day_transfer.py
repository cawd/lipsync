"""Frozen stock reader only, cross-day replication of the 24-shot depth study.

Use with tal_sessions.py's anonymized 106 public clips and stock base.pth.
Study priors exposed to this speaker are deliberately excluded. The first
two days are the only inputs to fitting. No query-side transcripts or
language-model scoring, no exported weights and no change to app defaults.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import sys

import torch

if __package__:
    from . import speaker_depth as depth, tal_sessions as tal
else:
    import speaker_depth as depth, tal_sessions as tal

session, require, few = depth.session, depth.require, depth.few
ARMS = ("zero", "repeat12", *depth.ARMS)
CONTRASTS = [("projection","zero"), ("projection","repeat12"),
             ("attention","projection"), ("encoder","projection")]


def protocol():
    base = depth.protocol("stock")
    del base["continued"]
    base.update(index=tal.INDEX, enrollment=tal.SUPPORT, arms=list(ARMS),
                collection="TaL1", supports=[1,2], checks=sorted(tal.DAYS))
    return base


def stock():
    base = Path("base.pth")
    vendor = depth.ft.SERVER / "vendor/auto_avsr"
    require(session.paired.digest(base) == session.paired.BASE, "Invalid base")
    spm = vendor / "spm/unigram"
    for name,digest in [("unigram5000_units.txt",session.fusion.public.UNITS),
                        ("unigram5000.model",session.fusion.public.TOKENIZER)]:
        require(session.paired.digest(spm / name) == digest, "Wrong vocabulary")
    os.environ.update(AUTO_AVSR_ROOT=str(vendor), LIPSYNC_MODEL=str(base.resolve()))
    sys.path.insert(0,str(vendor))
    from avsr import Recognizer
    model = Recognizer(training=True)
    model.video.requires_grad_(False).eval().cuda()
    session.fusion.verify_tokens(model.tokens, model.video, spm / "unigram5000_units.txt")
    return model


def predict():
    require(torch.cuda.is_available(), "Use the public CUDA worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    support, held = tal.reserve()
    model = stock()
    features = few.features(model,support)
    rows = [(features[r["path"]],model.labels(r["reference"]).cuda(),features[r["path"]])
            for r in support]
    training = depth.validate(rows)
    # Count words before fitting to confirm matched doses. Do not fit
    # multiple assigned "speakers": every row is from the same volunteer.
    halves = [training[:12],training[12:]]
    for batch,records in zip(halves,(support[:12],support[12:]),strict=True):
        require(sum(len(x) for x,_,_ in batch)==1613
                and sum(len(tal.words(r["reference"])) for r in records)==96,
                "Support counts differ")
    smaller = few.learn(model,features,support[:12]*2)
    unique = depth.suite(model, training, dict(predictions=held))["predictions"]
    active = sorted(held,key=lambda r:r["frames"])
    inputs = few.features(model,active)
    for name, update in (("zero",{}),("repeat12",{r["user"]:smaller for r in active})):
        lines = few.predict(model,inputs,active,update,session.fusion.WIDTH)
        by_id = {r["id"]:p for r,p in zip(active,lines,strict=True)}
        unique[name] = [by_id[r["id"]] for r in held]
    session.validate(unique, held, keys=ARMS)
    return dict(protocol=protocol(), predictions=unique)


def score(root,path):
    raw = path.read_bytes()
    packet = json.loads(raw)
    require(set(packet)=={"protocol","predictions"} and packet["protocol"]==protocol(),
            "Not a stock cross-day study")
    return dict(protocol=protocol(), predictions_sha256=sha256(raw).hexdigest(), selection=False,
                primary="all.attention_vs_projection", **tal.metrics(root,packet["predictions"],
                keys=ARMS,contrasts=CONTRASTS))


if __name__ == "__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    mode=cli.add_subparsers(dest="step",required=True)
    mode.add_parser("predict").set_defaults(output=Path("days-predictions.json"))
    local=mode.add_parser("score")
    for flag in ("root","predictions","output"):
        local.add_argument("--"+flag,type=Path,required=True)
    args=cli.parse_args()
    value=predict() if args.step=="predict" else score(args.root,args.predictions)
    data=session.encode(value)
    with args.output.open("xb") as f:
        f.write(data)
    print(args.step, "verified", sha256(data).hexdigest(),flush=True)
