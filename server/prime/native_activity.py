"""Signed Mac headless evidence on prompted public swallows and short speech.

This instrument deliberately never requests text or stores model outputs. The
reviewed windows are included in the 24-edge denominator. No processor or
model has to decide that the mouth is literally still for this test.
"""
import argparse
from hashlib import sha256
import json
import math
import os
from pathlib import Path
from statistics import median
from subprocess import run
import sys
import tarfile
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from prime import open_memory as phone, rest_hold as rest
from prime.replay_tuned import APP, validate_frames

FIELDS=("index","frames","words_present","frozen","blank_cost","mass","peak","token","expected","label_cost",
        "quiet","weak","blocked")
require=rest.require


def public(root,split="dev"):
    require(split in ("dev","test"),"Invalid split")
    folder=root/"rest-hold"/split
    rest.verify(folder,split=split)
    index=json.loads((folder/"index.json").read_bytes())["clips"]
    known={r["id"] for r in index if r["group"]=="closed"}
    items=[]
    def add(group, data, digest):
        require(sha256(data).hexdigest()==digest,"Control data changed")
        validate_frames(data)
        items.append((group,data))
    for r in index:
        if r["group"]!="closed":
            add("closed" if r["id"] in known else r["group"],
                (folder/r["group"]/(r["id"]+".gray")).read_bytes(),r["sha256"])
    require(len(items)==36,"Missing controls")
    with tarfile.open(root/"cloud/study.tar","r:") as archive:
        data=archive.extractfile(split+"/manifest.json").read()
    require(sha256(data).hexdigest()=={"dev":rest.DEV,"test":rest.TEST}[split],"Wrong TaL set")
    inventory=json.loads((root/"tal/inventory.json").read_bytes())
    checks={r["id"]:r["sha256"] for r in inventory if r.get("sha256")}
    for r in json.loads(data):
        key=r["id"]
        add("tal",(root/"tal"/(key+".gray")).read_bytes(),checks[key])
    folder=root/"frontier/liptype"
    _, lookup, groups=phone.phone(folder,split)
    for user in sorted(groups):
        available=[r for r in lookup.values() if r["speaker"]==user]
        for r in sorted(available,key=lambda x:(x["frames"],x["id"]))[:12]:
            add("short_phone",(folder/(r["id"]+".gray")).read_bytes(),r["sha256"])
    require(len(items)=={"dev":182,"test":195}[split],"Incomplete active comparison")
    if split=="test":
        # The only labeled message flagged by the historical motion scan.
        # Keep it out of the shortest-twelve comparison and report it separately.
        key="liptype_p08_v10_ph16_bd6034cb1e"
        add("flagged_phone",(folder/(key+".gray")).read_bytes(),lookup[key]["sha256"])
    return items


def run_probe(items, reader, *, preview=False):
    require(reader in ("Quick","Personal"),"Invalid reader")
    with TemporaryDirectory() as name:
        root=Path(name)
        for i,(_,video) in enumerate(items):
            (root/f"{i}.gray").write_bytes(video)
        (root/"manifest.json").write_text(json.dumps([dict(id=str(i),reference="hidden") for i in range(len(items))]))
        env={k:v for k,v in os.environ.items() if not k.startswith("LIPSYNC_")}
        env.update(LIPSYNC_BENCHMARK=name,LIPSYNC_STUDY_READER=reader)
        flags=["--preview"] if preview else []
        result=run([APP/"Contents/MacOS/LipSync","--study-reader","--activity-study",*flags],
                   check=True,text=True,env=env,capture_output=True,timeout=max(100,len(items)*3))
    lines=result.stdout.splitlines()
    require(lines.count("study-reader "+reader)==1,"Wrong model")
    records=[json.loads(x[9:]) for x in lines if x.startswith("activity ")]
    require(len(records)==len(items),"Missing measurements")
    rows=[]
    for i, ((group,data),values) in enumerate(zip(items,records,strict=True)):
        require(len(values)==len(FIELDS) and all(math.isfinite(x) for x in values)
                and values[:2]==[i,len(data)//7744] and all(x in (0,1) for x in values[2:4]+values[-3:]),
                "Bad measurement or order")
        row=dict(zip(FIELDS,values,strict=True))
        require(row["blocked"]==row["weak"]*row["quiet"] and
                row["weak"]==int(not row["frozen"] and row["token"]<.20) and
                not (preview and row["blocked"] and row["words_present"]),"Guard mismatch")
        row["group"]=group
        rows.append(row)
    return rows


def summarize(rows):
    def stats(values):
        return [round(v,5) for v in (min(values),median(values),max(values))]
    def panel(sub):
        return dict(n=len(sub),text=int(sum(r["words_present"] for r in sub)),
                    retained=int(sum(r["words_present"] and not r["blocked"] for r in sub)),
                    **{k:int(sum(r[k] for r in sub)) for k in ("frozen","quiet","weak","blocked")},
                    limits={k:stats([r[k] for r in sub]) for k in FIELDS[4:10]})
    groups={k:panel([r for r in rows if r["group"]==k]) for k in sorted({r["group"] for r in rows})}
    if {"closed","edges"} <= groups.keys():
        groups["all_edges"]=panel([r for r in rows if r["group"] in ("closed","edges")])
    return groups


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    cli.add_argument("--root",type=Path,default=Path("/tmp/ls5k"))
    cli.add_argument("--reader",choices=("Quick","Personal"),required=True)
    cli.add_argument("--split",choices=("dev","test"),default="dev")
    cli.add_argument("--output",type=Path,required=True)
    args=cli.parse_args()
    items=public(args.root,args.split)
    rows=run_probe(items,args.reader)
    # Check the actual release path for every control and a positive
    # example of each kind, including any rejected labeled recording.
    repeat=[i for i,row in enumerate(rows) if i<=36 or row["blocked"]
            or i==len(rows)-1 or row["group"]!=rows[i-1]["group"]]
    actual=run_probe([items[i] for i in repeat],args.reader,preview=True)
    for i,after in zip(repeat,actual,strict=True):
        before=rows[i]
        require(before["blocked"]==after["blocked"] and
                after["words_present"]==int(before["words_present"] and not before["blocked"]),
                "Different decision on release")
    strict=None
    if args.split=="test":
        index=json.loads((args.root/"rest-hold/test/index.json").read_bytes())["clips"]
        controls=[r for r in index if r["group"]!="closed"]
        subset=[r for c,r in zip(controls,rows[:36],strict=True) if not c["id"].startswith("take_06")]
        require(len(subset)==33,"Missing source exception")
        strict=summarize(subset)
    with args.output.open("x") as f:
        json.dump(dict(model=args.reader,split=args.split,records=rows,summary=summarize(rows),
                       strict_first=strict,release_checked=len(repeat)),f,allow_nan=False)
