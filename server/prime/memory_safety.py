"""Measure the risk of reusing a correction in a partly filled library.

Use only the signed public Quick study binary. Neither camera nor insertion runs.
One quarter of distinct prompts per person are saved before any later query.
Only numeric evidence can leave the scoring process. A second trial can use a
different, fixed library fraction for robustness. Reused queries are correlated.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

if __package__:
    from . import calibrated_repeat_native as native
else:
    import calibrated_repeat_native as native

study, require = native.study, native.require
api = native.native


def selected(samples, mode):
    if mode == "quarter":
        return [samples[i] for i in study.sparse(samples)]
    if mode == "all":
        return list(samples)
    require(mode in ("half","eighth"), "Unknown library")
    keys=sorted(samples,key=lambda x:sha256((mode+":"+x).encode()).digest())
    return keys[:max(1,len(keys)//{"half":2,"eighth":8}[mode])]


def replay(folder, inventory, samples, labels, checks):
    require(samples and len(samples)==len(set(labels)) and not set(samples).intersection(checks),
            "Invalid support")
    with TemporaryDirectory() as scratch:
        root=Path(scratch)
        rows=[]
        for i,key in enumerate(samples+checks):
            path=folder/(key+".gray")
            require(path.parent==folder and not path.is_symlink(),"Invalid study path")
            raw=path.read_bytes()
            require(len(raw)==inventory[key]["frames"]*7744 and sha256(raw).hexdigest()==inventory[key]["sha256"],
                    "Modified public sample")
            (root/f"{i}.gray").write_bytes(raw)
            present=i<len(samples)
            rows.append(dict(index=i,beams=[],enrollment=present,phrase=labels[i] if present else ""))
        (root/"repeat.json").write_text(json.dumps(rows))
        return api.run(root,"Quick",len(samples),len(checks))


def markers(row, targets, labels):
    """No transcript strings or public prompt IDs are retained in the evidence table."""
    saved=labels.index(targets) if targets in labels else -1
    best=row["nearest"]
    require(-1<=best<len(labels) and (best<0)==("match" not in row),"Missing nearest candidate audit")
    if best<0:
        return dict(saved=saved>=0,nearest=False,auto=False,manual=False)
    candidate=labels[best]
    words=study.gate.words
    saved_words=words(candidate)
    paths=[words(text) for text in row["beams"]]
    ev=row["match"]
    require(all(math.isfinite(x) for x in ev.values()) and ev["eligible"]>0, "Bad evidence")
    anchors=set(saved_words)
    costs=[api.repeat.edits(candidate,t) for t in row["beams"]]
    shared=[anchors.intersection(path) for path in paths]
    return dict(saved=saved>=0,nearest=best==saved,auto=row["automatic"]>=0,manual=row["manual"]>=0,
                via_legacy=row["legacy"]>=0, auto_hit=row["automatic"]==saved>=0,
                manual_hit=row["manual"]==saved>=0, words=len(saved_words), top_length=len(paths[0]),
                min_edits=min(costs), raw_edits=api.repeat.edits(targets,row["beams"][0]),
                n_shared=max(map(len,shared)), top_shared=len(shared[0]),
                unique_shared=len(set.union(*shared)),
                longest=max((len(w) for w in set.union(*shared)),default=0),
                count=len(labels), **ev)


def evaluate(folder,split,mode,details):
    require(folder.is_dir() and not folder.is_symlink(), "Missing public data")
    require(not details or split=="dev","Individual diagnostics restricted to development")
    refs,inventory,groups=study.source.phone(folder,split)
    app=api.repeat.APP
    api.repeat.verify(app/"Resources/MacReader.safetensors",api.repeat.MODEL)
    subprocess.run(["/usr/bin/codesign","--verify","--strict",str(app.parent)],check=True)
    binary=app/"MacOS/LipSync"
    before=sha256(binary.read_bytes()).hexdigest()
    counters, audit, speakers = {}, [], []
    for user,(examples,checks) in sorted(groups.items()):
        if not checks:
            continue
        samples=selected(examples, mode)
        labels=[refs[k] for k in samples]
        records=replay(folder,inventory,samples,labels,checks)
        targets=[refs[k] for k in checks]
        count=sum(t in labels for t in targets)
        totals=native.score(labels,targets,records,count)
        for name,row in totals.items():
            counters.setdefault(name,Counter()).update(row)
        speakers.append(dict(enrolled=len(labels),**totals))
        if details:
            audit.extend(dict(speaker=len(speakers),**markers(row,t,labels))
                         for row,t in zip(records,targets,strict=True))
        print("Batch",len(speakers),len(checks),flush=True)
    expected={"dev":234,"test":309}[split]
    require(sum(counters.get(k,{}).get("queries",0) for k in ("repeats","unsaved"))==expected
            and sha256(binary.read_bytes()).hexdigest()==before,"Incomplete or changed study")
    return dict(split=split, mode=mode, binary=before, scores=counters, speakers=speakers,
                **(dict(details=audit) if details else {}))


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("--phone",type=Path,required=True)
    cli.add_argument("--output",type=Path,required=True)
    cli.add_argument("--mode",choices=("all","quarter","half","eighth"),required=True)
    cli.add_argument("--split",choices=("dev","test"),required=True)
    cli.add_argument("--details",action="store_true")
    args=cli.parse_args()
    require(not args.output.exists() and not args.output.is_symlink(),"Fresh output required")
    result=evaluate(args.phone,args.split,args.mode,args.details)
    with args.output.open("x") as f:
        json.dump(result,f,allow_nan=False)
    print("Completed",args.split,args.mode)
