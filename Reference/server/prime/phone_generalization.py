"""Blind public phone study. Four examples per person, unrelated test text.

One verified take per speaker and requested prompt. Other trials used repeats
from the same public collection. The two groups of users share prompt text,
as expected for the LipType experiment. No enrolled text can appear in any
check. Keep the source manifest and full scoring key on the local machine.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory

if __package__:
    from . import open_memory as memory
else:
    import open_memory as memory

NOTICE="7f7695a3ceeea8d1dc9bb6c127175dbf2e61c3b3c8bfe1b9c90b253e29509fe5"
INDEX={"dev":"f876de3a66d5aa92181c7743131a196dd4443100f5d95c4ca57b28d9ae786cd7",
       "test":"99cdab619204cb25b11a6f1538e125466ddbf6940b7e583670c8f6c9911f39c4"}
SIZES={"dev":(4,16,110),"test":(5,20,157)}


def require(ok,reason):
    if not ok:
        raise ValueError(reason)


def encode(value):
    return json.dumps(value,sort_keys=True,allow_nan=False,separators=(",",":")).encode()


def select(groups):
    """Greedy cover on availability alone. Hash resolves ties without outcomes."""
    require(groups and all(isinstance(v,set) and len(v)>4 for v in groups.values()),
            "Need four examples and queries per user")
    labels=[]
    while True:
        counts=Counter(t for v in groups.values() if len(v.intersection(labels))<4
                       for t in v if t not in labels)
        if not counts:
            break
        labels.append(min(counts,key=lambda t:(-counts[t],sha256(t.encode()).digest())))
    require(all(len(v.intersection(labels))>=4 and v.difference(labels) for v in groups.values()),
            "A user has no remaining queries")
    return labels


def layout(folder,split):
    require(not folder.is_symlink() and memory.digest(folder/"SOURCE.txt")==NOTICE,"Unexpected phone data")
    groups={}
    for cohort in SIZES:
        refs,inventory,people=memory.phone(folder,cohort)
        for user,(first,_) in people.items():
            if len(first)<=4:
                require(user==12 and len(first)==1, "Unexpected incomplete user")
                continue
            available={refs[k].lower():k for k in first}
            require(len(available)==len(first) and user not in groups,"Duplicate person or phrase")
            groups[user]=available
    enroll=select({u:set(v) for u,v in groups.items()})
    require(len(enroll)==8 and len(groups)==9, "Changed support union")
    people=sorted(set(groups) & dict(dev=memory.DEVELOPMENT,test=memory.HOLDOUT)[split])
    rows,files,answers=[],[],{}
    for i,u in enumerate(people):
        choices=groups[u]
        fit=[choices[label] for label in enroll if label in choices][:4]
        checks=sorted((choices[v] for v in set(choices)-set(enroll)),key=lambda k:inventory[k]["sha256"])
        for key in fit+checks:
            ident=f"{len(rows):04}"
            item=inventory[key]
            data=dict(id=ident,user=f"p{i}",file=ident+".gray",sha256=item["sha256"],frames=item["frames"])
            if key in fit:
                data.update(role="fit",reference=refs[key])
            else:
                data.update(role="check")
                answers[ident]=refs[key]
            rows.append(data)
            files.append(folder/(key+".gray"))
    require((len(people),len(rows)-len(answers),len(answers))==SIZES[split] and
            len(set(t.lower() for t in answers.values()))==52 and
            not set(enroll).intersection(t.lower() for t in answers.values()) and
            len({r["sha256"] for r in rows})==len(rows),"Changed study layout")
    return rows,files,answers


def load_stage(root,split):
    folder=root/f"camera-{split}"
    require(not folder.is_symlink() and memory.digest(folder/"SOURCE.txt")==NOTICE
            and memory.digest(folder/"index.json")==INDEX[split], "Incorrect or unsealed packet")
    rows=json.loads((folder/"index.json").read_bytes())
    names={"index.json","SOURCE.txt"}
    fit,held=[],[]
    for i,r in enumerate(rows):
        path=folder/r["file"]
        require(r["file"]==f"{i:04}.gray" and 5<=r["frames"]<=375 and
                path.stat().st_size==r["frames"]*7744 and memory.digest(path)==r["sha256"]
                and (r["role"]=="fit")==("reference" in r),"Corrupt or labeled query")
        (fit if r["role"]=="fit" else held).append(dict(r,path=str(path)))
        names.add(path.name)
    require({p.name for p in folder.iterdir()}==names,"Unexpected staged files")
    return fit,held


def prepare(folder,parent,split):
    rows,files,_=layout(folder,split)
    name=f"camera-{split}"
    target=parent/name
    raw=encode(rows)
    require(not target.exists() and not target.is_symlink() and sha256(raw).hexdigest()==INDEX[split],
            "Changed plan or existing packet")
    with TemporaryDirectory(dir=parent) as temp:
        child=Path(temp)/name
        child.mkdir()
        for r,p in zip(rows,files,strict=True):
            require(memory.digest(p)==r["sha256"], "Corrupt public image")
            (child/r["file"]).write_bytes(p.read_bytes())
        (child/"index.json").write_bytes(raw)
        (child/"SOURCE.txt").write_bytes((folder/"SOURCE.txt").read_bytes())
        load_stage(Path(temp),split)
        child.rename(target)


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("--phone",type=Path,required=True)
    cli.add_argument("--split",choices=SIZES,required=True)
    cli.add_argument("--output",type=Path,required=True)
    args=cli.parse_args()
    prepare(args.phone,args.output,args.split)
    print("Verified",args.split,SIZES[args.split],INDEX[args.split])
