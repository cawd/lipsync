"""Read-only, paired veto experiment for Apple model edits on archived public beams.

Only score same-length changes available in the existing candidate arrays.
Treat all other edits as unchanged here. Results isolate the effect of this
decision, not the full shipping cleanup. No app launch, network or private
transcripts. The synthetic driver and this one use the actual Mac APIs.
"""
import argparse
from collections import Counter
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import sys

SERVER=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(SERVER))
import eval5k as source

SELECTION="1a110c27be1d28ab412d603b34106a5fc8976a6b12d1fccd4c03132797c0b24b"
RESOURCES=SERVER.parent/"DerivedData/Build/Products/Release/LipSync.app/Contents/Resources"
STEPS=("picked","agreed","alternate")


def public():
    folder=source.WORK
    if source.digest(folder/"selection.json")!=SELECTION:
        raise ValueError("Public selection changed")
    files=json.loads((folder/"selection.json").read_bytes())["inputs"]
    refs={(g,r["id"]):r["reference"] for g in source.GROUPS for r in
          json.loads((folder/"inputs"/g/"manifest.json").read_bytes())}
    rows=source.restore()
    pins={r["sha256"]:(r["group"],r["id"],r["words"]) for r in files}
    if (len(rows)!=5000 or len(pins)!=5000 or {r["hash"] for r in rows}!=set(pins)
            or sum(r["words"] for r in rows)!=75114):
        raise ValueError("Unexpected frozen public panel")
    for r in rows:
        if pins[r["hash"]]!=(r["group"],r["id"],r["words"]):
            raise ValueError("Reordered public inputs")
        label=refs[(r["group"],r["id"])]
        if len(source.words(label))!=r["words"]:
            raise ValueError("Invalid reference length")
        for name in source.MODELS:
            beams=r[name]["beams"]
            if (not 1<=len(beams)<=3 or source.word_errors(label,beams[0])!=r[name]["errors"]):
                raise ValueError("Original reading changed")
            yield name,r["group"],label,beams


def tally(count,output,ref,beams):
    if not (1<=len(beams)<=3 and type(output.get("possible")) is bool and
            all(type(output.get(k)) is int and 0<=output[k]<len(beams) for k in STEPS) and
            output["agreed"] in (0,output["picked"]) and output["alternate"] in (0,output["agreed"])):
        raise ValueError("Inconsistent decision")
    margin=output.get("margin")
    if output["picked"] and not (output["possible"] and type(margin) in (int,float)
                                and math.isfinite(margin) and (margin>0)==bool(output["agreed"])
                                and len(beams[0].split())==len(beams[output["picked"]].split())):
        raise ValueError("Unverified candidate strength")
    count["clips"]+=1
    count["words"]+=len(source.words(ref))
    count["possible"]+=output["possible"]
    raw=source.word_errors(ref,beams[0])
    count["raw"]+=raw
    count["raw_exact"]+=raw==0
    for stage in STEPS:
        k=output[stage]
        after=source.word_errors(ref,beams[k]) if k else raw
        for name,value in dict(swaps=k!=0,errors=after,exact=after==0,improved=after<raw,hurt=after>raw,
                               lost=raw==0<after,gained=after==0<raw).items():
            count[f"{stage}_{name}"]+=value


def replay(executable,rows):
    if not executable.is_file() or executable.is_symlink() or not RESOURCES.is_dir():
        raise ValueError("Use the local tool and signed Mac build")
    scores={k:Counter() for k in source.MODELS}
    cleanup,times=[],[]
    with subprocess.Popen([str(executable.absolute()),str(RESOURCES)],text=True,
                          stdin=subprocess.PIPE,stdout=subprocess.PIPE) as worker:
        try:
            for start in range(0,len(rows),100):
                batch=rows[start:start+100]
                worker.stdin.write(json.dumps([r[3] for r in batch])+"\n")
                worker.stdin.flush()
                result=json.loads(worker.stdout.readline())
                for (name,group,ref,beams),out in zip(batch,result,strict=True):
                    tally(scores[name],out,ref,beams)
                    if out["possible"]:
                        cleanup.append(out["milliseconds"])
                    if out["picked"]:
                        times.append(out["verifyMilliseconds"])
                if start%1000==900:
                    print("paired clips",(start+100)//2,"measured edits",len(times),flush=True)
            worker.stdin.close()
            if worker.wait(timeout=15):
                raise ValueError("Mac scorer failed")
        finally:
            if worker.poll() is None:
                worker.terminate()
    def timing(t):
        values=sorted(t)
        return [round(values[int(q*len(t))],2) for q in (.5,.95)] if t else []
    return dict(scores=scores,apple_ms=timing(cleanup),additional_ms=timing(times),
                selection=SELECTION,driver=hashlib.sha256(executable.read_bytes()).hexdigest())


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    cli.add_argument("--executable",required=True,type=Path)
    cli.add_argument("--output",required=True,type=Path)
    args=cli.parse_args()
    if sys.platform!="darwin" or args.output.exists() or args.output.is_symlink():
        cli.error("Mac and fresh output required")
    report=replay(args.executable,list(public()))
    with args.output.open("x") as f:
        json.dump(report,f,allow_nan=False)
    print(json.dumps(report))
