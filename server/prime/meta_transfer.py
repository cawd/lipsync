"""Blind evaluation of fixed strength adjustments to four-clip public speaker fits.

Use gain-history.json on both worker and scoring host. The score command
requires the prediction packet, the SHA-256 of the frozen gain record, and a
local public root. Never send sealed/ to the worker.
"""
import argparse
import json
import os
from pathlib import Path

import torch

if __package__:
    from . import meta_gains as meta
else:
    import meta_gains as meta

panel, prior, require, depth = meta.panel, meta.prior, meta.require, meta.depth
tal = panel.day.tal
OWN = ("zero", "attention", "tied", "grouped")
ARMS = (*OWN, "other_attention", "other_grouped")
CONTRASTS = (("grouped", "attention"), ("grouped","tied"), ("grouped","zero"),
             ("attention", "zero"), ("tied", "attention"))
CROSS = (("grouped","other_grouped"), ("attention","other_attention"),
         ("other_grouped", "other_attention"))


def protocol(split, pin, gains):
    require(split in ("days", *panel.COUNTS), "Unknown target population")
    return dict(version=1, fit=meta.TRAIN, gains=gains, gain_sha256=pin,
                cohort=split, panel=tal.INDEX if split=="days" else prior.PANELS[split],
                arms=list(OWN if split=="days" else ARMS), beam=6, first_day_only=split=="days")


def adapt(model, rows, gains):
    packet = panel.fit_one(model, rows, attention_only=True)["attention"]
    change = meta.delta(model.video, packet)
    return dict(attention=packet, **{k:meta.fold(model.video, change, strength)
                                     for k,strength in gains.items()})


def first_day(support):
    chosen = [dict(r,user="single") for r in support if r["session"]==1]
    require(len(chosen)==4 and len({r["id"] for r in chosen})==4 and
            all(r.get("role")=="fit" for r in chosen), "Expected four day-one examples")
    return chosen


def predict(split,gains):
    require(torch.cuda.is_available(), "Use the public GPU worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    model = panel.day.stock()
    if split=="days":
        support, held = tal.reserve()
        fitted = adapt(model, first_day(support), gains)
        fitted["zero"]={depth.PROJECTION:model.video.proj_encoder.weight.detach().clone()}
        table = depth.decode(model,held,fitted,arms=OWN)
        return [dict(id=r["id"], **{name:table[name][i] for name in OWN}) for i,r in enumerate(held)]
    support, held = prior.panel(Path.cwd(), split)
    groups, donors = panel.people(support,held)
    fits = {user:adapt(model,rows,gains) for user,rows in groups.items()}
    result = panel.decode(model,held,fits,donors,arms=ARMS)
    panel.unpack(result, held, keys=ARMS)
    return result


def summarize(held, refs, outputs):
    groups = [r["user"] for r in held]
    counts = [len(panel.few.beam.ev.words(ref)) for ref in refs]
    metrics, errors = {}, {}
    for key in ARMS:
        metrics[key],errors[key] = panel.paired.metrics(refs,outputs[key])
    comparisons = {f"{after}_vs_{before}":panel.compare(groups, counts, errors[after],errors[before])
                   for after,before in (*CONTRASTS,*CROSS)}
    own, donor = comparisons["grouped_vs_attention"], comparisons["other_grouped_vs_other_attention"]
    interaction = own["delta_errors"] - donor["delta_errors"]
    advance = (all(metrics["grouped"]["errors"] < metrics[k]["errors"]
                   for k in ("zero","attention","tied","other_grouped"))
               and metrics["grouped"]["exact"] >= metrics["attention"]["exact"])
    return dict(scores=metrics, comparisons=comparisons, own_minus_donor_delta_errors=interaction,
                advance=advance)


def score(protocol, file, root):
    require(file.is_file() and not file.is_symlink() and file.stat().st_size<=8_000_000,
            "Missing or overlong results")
    raw = file.read_bytes()
    p = json.loads(raw)
    require(set(p)=={"protocol","predictions"} and prior.encode(p["protocol"])==prior.encode(protocol),
            "Wrong prediction protocol")
    split = protocol["cohort"]
    if split=="days":
        folder = root/"tal-sessions"
        _, held = tal.split(json.loads(prior.checked(folder/"index.json",tal.INDEX)))
        outputs = panel.unpack(p["predictions"],held,keys=OWN)
        result = tal.metrics(folder,outputs,keys=OWN,contrasts=CONTRASTS)
    else:
        folder = root/"clean-prior"
        rows = json.loads(prior.checked(folder/f"panel-{split}/index.json",prior.PANELS[split]))
        support, held = ([r for r in rows if r["role"]==tag] for tag in ("fit","check"))
        groups, _ = panel.people(support,held)
        outputs = panel.unpack(p["predictions"],held,keys=ARMS)
        refs = prior.panel_references(folder,split,held)
        report = summarize(held,refs,outputs)
        require((len(groups),len(held),report["scores"]["zero"]["words"])==panel.COUNTS[split][:3],
                "Changed evaluation panel")
        result = {"all":report}
    return dict(protocol=protocol, predictions_sha256=prior.digest(raw),
                primary="all.grouped_vs_attention", **result)


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("step",choices=("predict","score"))
    cli.add_argument("--split", choices=("days", *panel.COUNTS), required=True)
    cli.add_argument("--gains",type=Path,default=Path("gain-history.json"))
    cli.add_argument("--gain-sha256",required=True)
    cli.add_argument("--root", type=Path,default=Path("/tmp/ls5k"))
    cli.add_argument("--predictions",type=Path)
    cli.add_argument("--output",type=Path,required=True)
    args=cli.parse_args()
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a fresh output")
    gains=meta.verify_gains(args.gains,args.gain_sha256)
    spec=protocol(args.split,args.gain_sha256,gains)
    if args.step=="predict":
        result=dict(protocol=spec,predictions=predict(args.split,gains))
    else:
        require(args.predictions, "Predictions are required")
        result=score(spec,args.predictions,args.root)
    wire=prior.encode(result)
    with args.output.open("xb") as f:
        f.write(wire)
    print(args.step,args.split,prior.digest(wire),flush=True)
