"""Prepare a public TaL speaker-disjoint study from the archived public inputs.

Keep the one-per-speaker pilot and the repeated shared prompts out of all
partitions. Use held-out speakers first when identical prompts recur. No model
is involved in selection. This script never performs an upload.
"""
import argparse
from collections import Counter,defaultdict
import hashlib
import io
import json
import os
from pathlib import Path
import re
import tarfile


def speaker(key):
    if not re.fullmatch(r"TaL(?:1_day[0-9]+(?:_no_vid_sync)?|80_[0-9]+[mf][a-z])_[0-9]+_x?sil",key):
        raise ValueError("Expected a public TaL identifier")
    return "TaL1" if key.startswith("TaL1_") else key.split("_")[1]


def normalized(text):
    return "".join(re.findall(r"\w+",text.casefold())).replace("_","")


def partitions(rows):
    by_user=defaultdict(list)
    counts=Counter(normalized(r["reference"]) for r in rows)
    for r in rows:
        by_user[speaker(r["id"])].append(r)
    users=sorted(by_user,key=lambda s: hashlib.sha256(("speaker-v1/"+s).encode()).digest())
    if len(users)!=82:
        raise ValueError("Incomplete TaL population")
    excluded=set()
    for group in by_user.values():
        prior=min(group,key=lambda row:row["sha256"])
        excluded.add(normalized(prior["reference"]))
    used=set()
    result={}
    for split,group in (("test",users[:12]),("dev",users[12:24]),("train",users[24:])):
        examples=[]
        for user in group:
            for row in by_user[user]:
                phrase=normalized(row["reference"])
                if phrase in excluded or not phrase or counts[phrase]>4:
                    continue
                if row["sha256"] in used:
                    raise ValueError("Duplicate recording")
                used.add(row["sha256"])
                examples.append(row)
        if {speaker(r["id"]) for r in examples}!=set(group):
            raise ValueError("Empty speaker after exclusions")
        excluded.update(normalized(r["reference"]) for r in examples)
        result[split]=examples
    return result


def write(archive,name,data):
    info=tarfile.TarInfo(name)
    info.size=len(data)
    info.mode=0o600
    archive.addfile(info,io.BytesIO(data))


def prepare(source,selection,output):
    snapshot=json.loads(selection.read_bytes())
    inventory={r["id"]:r for r in snapshot["inputs"] if r["group"]=="tal"}
    labels=json.loads((source/"manifest.json").read_bytes())
    if len(labels)!=1503 or len(inventory)!=1503 or {r["id"] for r in labels}!=set(inventory):
        raise ValueError("Unexpected public manifest")
    rows=[]
    for row in labels:
        key=row["id"]
        if set(row)!={"id","reference"} or hashlib.sha256(row["reference"].encode()).hexdigest()!=inventory[key]["label"]:
            raise ValueError("Unexpected public reference")
        rows.append(dict(**row,sha256=inventory[key]["sha256"]))
    groups=partitions(rows)
    stats={}
    with tarfile.open(output,"x") as archive:
        for split,items in groups.items():
            labels=[]
            for row in items:
                key=row["id"]
                file=source/(key+".gray")
                if file.is_symlink() or not file.is_file():
                    raise ValueError("Invalid public file")
                payload=file.read_bytes()
                if hashlib.sha256(payload).hexdigest()!=row["sha256"]:
                    raise ValueError("Public video identity mismatch")
                write(archive,split+"/"+file.name,payload)
                labels.append(dict(id=key,reference=row["reference"]))
            write(archive,split+"/manifest.json",json.dumps(labels).encode())
            write(archive,split+"/SOURCE.txt",(source/"SOURCE.txt").read_bytes())
            stats[split]=dict(speakers=len({speaker(r["id"]) for r in items}),clips=len(items),
                              phrases=len({normalized(r["reference"]) for r in items}))
    return stats


if __name__=="__main__":
    os.umask(0o077)
    parser=argparse.ArgumentParser(description=__doc__)
    for arg in ("source","selection","output"):
        parser.add_argument(arg,type=Path)
    args=parser.parse_args()
    print(json.dumps(prepare(args.source,args.selection,args.output)),flush=True)
