"""Local assessment of the three-reader, three-seed weight averaging trial."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path

if __package__:
    from . import reader_average as trial
else:
    import reader_average as trial

require, session, depth, tal = trial.require, trial.session, trial.depth, trial.tal
GROUPS = trial.transfer.GROUPS
REFERENCE = {"stock":("stock-current.json", trial.transfer.stock_design()),
             "clean":("base-depth.json", trial.transfer.design(trial.CHECKPOINT,trial.DATA))}


def paired(rows, refs, predictions):
    groups=[r["session"] for r in rows]
    counts=[len(session.fusion.beam.ev.words(t)) for t in refs]
    scores,losses,comparisons={},{},{}
    for name,paths in predictions.items():
        scores[name],losses[name]=session.paired.metrics(refs,paths)
    pairs=[(f"{k}_averaged","stock_averaged") for k in trial.MODELS if k!="stock"]
    pairs.extend((f"{k}_averaged",f"{k}_{a}") for k in trial.MODELS for a in trial.ARMS[:-1])
    for new,old in pairs:
        effect=session.paired.compare(groups,counts,losses[old],losses[new])
        for which in ("hurt","improved"):
            effect["sessions_"+which]=effect.pop("speakers_"+which)
        comparisons[f"{new}_vs_{old}"]=effect
    return dict(scores=scores,comparisons=comparisons,clips=len(rows),words=sum(counts))


def improves(scores):
    after,before=scores["midpoint_averaged"],scores["stock_averaged"]
    return after["errors"]<before["errors"] and after["exact"]>=before["exact"]


def score(folder,root):
    reserve,later,days=root/"reserve",root/"frontier/conversation-mix/continued",root/"tal-sessions"
    _,held=session.split(session.read(reserve/"index.json",depth.cohort.INDEX))
    _,second=tal.split(session.read(days/"index.json",tal.INDEX))
    extra=depth.cohort.extra_rows(later)
    groups=dict(zip(GROUPS,(held,extra,second),strict=True))
    require([len(g) for g in groups.values()]==[200,300,82], "Incorrect cohort")
    devices,digests,changes=set(),{},{}
    outputs={key:{} for key in groups}

    def read(name):
        p=folder/name
        require(p.is_file() and not p.is_symlink() and p.stat().st_size<=10_000_000,
                "Invalid public predictions")
        raw=p.read_bytes()
        digests[name]=sha256(raw).hexdigest()
        return json.loads(raw)

    for name in trial.MODELS:
        data=read(f"averaged-{name}.json")
        require(set(data)=={"design","device",*GROUPS} and data["design"]==trial.design(name)
                and data["device"].startswith("NVIDIA "), "Unexpected recipe or worker")
        devices.add(data["device"])
        for key,rows in groups.items():
            session.validate(data[key],rows,keys=trial.ARMS)
            outputs[key].update({f"{name}_{k}":v for k,v in data[key].items()})
        if name in REFERENCE:
            file,design=REFERENCE[name]
            anchor=read(file)
            require(anchor["design"]==design, "Changed reference protocol")
            changes[name]={k:sum(a[0]!=b[0] for a,b in zip(data[k]["fit42"],anchor[k]["attention"],strict=True))
                           for k in groups}
    require(len(devices)==1, "Mixed devices")
    # Only unseal after all predictions and reference checks are complete.
    labels=session.read(later/"manifest.json",depth.cohort.MANIFEST)[-300:]
    require([r["id"] for r in labels]==[r["id"] for r in extra],"Different queries")
    texts=dict(reserve=session.reference_sets(reserve,held)[0],later=[r["reference"] for r in labels],
               days=tal.reference_sets(days,second)[0])
    metrics={key:paired(rows,texts[key],outputs[key]) for key,rows in groups.items()}
    require([metrics[g]["words"] for g in GROUPS]==[2866,2426,851], "Changed scoring key")
    return dict(devices=sorted(devices),digests=digests,seed42_changes=changes,
                protocols={name:trial.design(name) for name in trial.MODELS},
                advance=all(improves(s["scores"]) for s in metrics.values()),**metrics)


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("--root",type=Path,default=Path("/tmp/ls5k"))
    cli.add_argument("--folder",type=Path,required=True)
    args=cli.parse_args()
    target=args.folder/"average-scores.json"
    require(not target.exists() and not target.is_symlink(), "Use a fresh result file")
    result=score(args.folder,args.root)
    with target.open("xb") as out:
        out.write(session.encode(result))
    print("Repeat changes",result["seed42_changes"],"advance",result["advance"])
    for k in GROUPS:
        print(k," ".join(f'{name} {v["errors"]}/{v["exact"]}' for name,v in result[k]["scores"].items()))
