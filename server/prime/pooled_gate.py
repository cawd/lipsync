"""Pick one public candidate on TaL development before decoding external data.

Screen each run by greedy CTC. Choose between screened runs by joint decoding.
Report both independent cohorts with and without the new weights. Never install.
"""
from pathlib import Path
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import subprocess
import sys

if __package__:
    from .pooled_study import TRIALS, ROOT, SPLIT
else:
    from pooled_study import TRIALS, ROOT, SPLIT

PRIOR = "f838b06eb4db0c507729111628f88adf3b59578129add2bfe4b0631e7dda4b1a"


def select(folder, trials=TRIALS, baseline=463):
    candidates=[]
    for key in trials:
        scores=[json.loads(line) for line in (folder/(key+".ctc")).read_text().splitlines()]
        if (len(scores)!=6 or [r["epoch"] for r in scores]!=list(range(6)) or
                any(r["dataset_sha256"]!=SPLIT or not r["complete"] or r["words"]!=761 for r in scores)):
            raise ValueError("Incomplete development sweep")
        best=min(scores[1:],key=lambda s:(s["word_errors"],s["teacher_forced_joint_loss"]))
        base,trial=[json.loads(line) for line in (folder/(key+".beam")).read_text().splitlines()]
        if (base["errors"]!=681 or base["model"]!="stock" or trial["model"]!="trial" or
                any(r["digest"]!=SPLIT or r["width"]!=6 or r["words"]!=761 for r in (base,trial))):
            raise ValueError("Mismatched attention validation cohort")
        candidates.append((trial["errors"],-trial["exact"],best["word_errors"],key,best["epoch"]))
    errors,negative_exact,ctc,key,epoch=min(candidates)
    return dict(key=key,epoch=epoch,errors=errors,exact=-negative_exact,greedy=ctc,
                beats_prior_dev=errors<baseline)


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f,"sha256").hexdigest()


def freeze():
    selection=select(Path("."))
    packet=Path(selection["key"])/("epoch-%03d.pt"%selection["epoch"])
    selection["sha256"]=digest(packet)
    selection["path"]=str(packet)
    with open("selected.json","x") as out:
        json.dump(selection,out)
    print(json.dumps(selection),flush=True)


def check(which):
    # Fail closed on missing or changed artifacts.
    selection=json.loads(Path("selected.json").read_text())
    if selection["key"] not in TRIALS or selection["path"]!=f"{selection['key']}/epoch-{selection['epoch']:03d}.pt":
        raise ValueError("Invalid model selection")
    packet=Path(selection["path"])
    if digest(packet)!=selection["sha256"]:
        raise ValueError("Candidate changed")
    if which=="tal":
        cmd=[sys.executable,"-B","-u",str(ROOT/"attention_eval.py"),"--public-data-only",
             "--base","base.pth","--data","test","--checkpoint",str(packet),"--batch-size","6","--width","6"]
        subprocess.run(cmd,check=True)
    else:
        if digest(Path("prior.pt"))!=PRIOR:
            raise ValueError("Prior changed")
        def score(source):
            cmd=[sys.executable,"-B","-u",str(ROOT/"liptype_score.py"),"--public-data-only"]
            if source:
                cmd.extend(["--checkpoint",source])
            return subprocess.check_output(cmd, text=True)
        # The H100 has room for all three decoders. Keep stdout ordered
        # and fail if even one of the blinded replays is incomplete.
        with ThreadPoolExecutor(max_workers=3) as workers:
            for result in workers.map(score, (None,"prior.pt",str(packet))):
                print(result, end="", flush=True)


if __name__=="__main__":
    os.umask(0o077)
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only",action="store_true",required=True)
    parser.add_argument("stage",choices=["freeze","tal","liptype"])
    stage=parser.parse_args().stage
    if stage=="freeze":
        freeze()
    else:
        check(stage)
