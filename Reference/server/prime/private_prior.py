"""Mac-only transfer of a frozen public prior to the 42-example local cohort.

Use --offline-study and a fresh private temporary folder. The calibrated reader
never leaves this Mac or replaces any installed model. The extra checkpoint
path is deliberately fixed to the locally verified public research archive.
"""
import argparse
import contextlib
from hashlib import file_digest
import json
import os
from pathlib import Path
import platform
import sys
from time import monotonic

import torch

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0,str(SERVER))
from prime import private_depth as local
from prime import reader_average as study
from prime.verify_overnight import check

require, export, clean = local.require, local.export, study.clean
PUBLIC = SERVER/"data/prime-pilot/frontier/clean"
PINS = dict(clean=study.CHECKPOINT,
           balanced="d60a99ffbb58a5d540539e36a56d2a2f0d1ae1add9102ef08b7f73ccb0033efe")


def install(video,name):
    require(name in PINS, "Unknown public experiment")
    path=PUBLIC/(name+"-four.pt")
    require(path.is_file() and not path.is_symlink() and path.resolve()==path.absolute(),
            "Use the local archive")
    with path.open("rb") as f:
        require(file_digest(f,"sha256").hexdigest()==PINS[name], "Changed public checkpoint")
        f.seek(0)
        spec=clean.prior_spec(PINS[name],study.DATA,balanced=name=="balanced")
        weights=clean.validate_packet(torch.load(f,map_location="cpu",weights_only=True),spec)
    clean.install_clean(video,weights)


def summarize(scores):
    groups=scores["cohorts"]
    require(list(groups)==["calibration","practice","later"] and
            [row["clips"] for row in groups.values()]==[6,6,5] and
            [row["words"] for row in groups.values()]==[38,41,40], "Cohort changed")
    counts={key:{metric:sum(row[key][metric] for row in groups.values())
                 for metric in ("errors","exact")} for key in ("raw","clean")}
    return dict(**scores,**counts)


def run(root,names):
    require(platform.system()=="Darwin" and platform.machine()=="arm64","Mac-only study")
    require(names and set(names)<=PINS.keys() and len(set(names))==len(names),"Duplicate or unknown arm")
    check(export.BASE,export.BASE_SHA256)
    os.environ["LIPSYNC_MODEL"]=str(export.BASE.absolute())
    torch.set_num_threads(2)
    torch.set_num_interop_threads(1)
    from avsr import Recognizer
    folder=local.directory(root)
    fit,held=local.cohort()
    paths,report={},{}
    for name in names:
        model=Recognizer(training=True)
        install(model.video,name)
        data=local.examples(model,fit)
        start=monotonic()
        update=local.learn(model,data,"attention")
        seconds=round(monotonic()-start,2)
        export.apply_updates(model.video,update)
        path=folder/(name+".safetensors")
        with open(os.devnull,"w") as sink,contextlib.redirect_stdout(sink):
            export.write_reader(model.video,path)
        paths[name]=path
        report[name]=dict(fit_seconds=seconds,source=PINS[name],count=len(fit),passes=4,seed=42)
        del model,data,update
        print(name,"fit seconds",seconds,flush=True)
    # The app copy only ever sees numbered frames with a constant placeholder.
    for name,path in paths.items():
        report[name].update(summarize(local.field.replay(path,held)))
        print(name,report[name]["raw"],report[name]["clean"],flush=True)
    with (folder/"scores.json").open("x") as f:
        json.dump(report,f,allow_nan=False)
    return report


if __name__=="__main__":
    os.umask(0o077)
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--offline-study",required=True,action="store_true")
    p.add_argument("--output",required=True,type=Path)
    p.add_argument("--base",action="append",choices=tuple(PINS))
    args=p.parse_args()
    run(args.output,args.base or list(PINS))
