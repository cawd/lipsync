"""Single-machine replay of the fixed public Q/V adaptation experiment.

Run on the Mac only. The model and any intermediate overlays are sensitive.
No networking, no writes to the running app, no updating stored examples or
reader choices. Use a new folder beneath a private temporary directory.
"""
import argparse
import contextlib
from hashlib import sha256
import json
import os
from pathlib import Path
import platform
import sys
from tempfile import gettempdir
from time import monotonic

import torch

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0,str(SERVER))
from prime import export_tuned as export
from prime import field_replay as field
from prime import practice


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def directory(root):
    target = root.resolve()
    require(not root.is_symlink() and not root.exists() and
            any(target.is_relative_to(x.resolve()) for x in (Path("/tmp"),Path(gettempdir())))
            and not any(x.suffix.lower()==".app" for x in target.parents),
            "Create a new, private temporary folder")
    target.mkdir(mode=0o700)
    return target


def cohort():
    rows, held = field.populations()
    reference = practice.HOME / "Research/field-20261225/field.pt"
    require(not reference.is_symlink(),"Unexpected training archive")
    receipt = torch.load(reference,weights_only=True,map_location="cpu")
    # Fail closed if new personal corrections have altered the fixed study.
    require(len(rows)==42 and receipt["training_sha256"]==practice.identity(rows) and
            receipt["base_sha256"]==export.BASE_SHA256 and
            [(k,len(v)) for k,v in held.items()]==[("calibration",6),("practice",6),("later",5)],
            "Archived study changed, define a new chronological split")
    return rows, held


def examples(model,rows,mirrored=False):
    data = []
    for label,pixels in rows:
        field.validate_frames(pixels)
        x = model.features(pixels)[0].detach()
        y = model.labels(label)
        require(0<len(y) and len(y)+int((y[1:]==y[:-1]).sum())<=len(x) and torch.isfinite(x).all(),
                "Unusable support example")
        alt = x
        if mirrored:
            image = torch.frombuffer(bytearray(pixels),dtype=torch.uint8).view(-1,88,88)
            alt = model.features(image.flip(-1).contiguous().numpy().tobytes())[0].detach()
        data.append((x,y,alt))
    return data


def learn(model, data, name, epochs=4, seed=42):
    from prime.personal_study import fit
    require(name in ("projection","attention","augmented") and len(data) in (18,28,32,42)
            and epochs in (4,12) and seed in (42,7,77), "Unrecognized study")
    blocks = tuple(range(12)) if name!="projection" else ()
    recipe = (name,.00125,name=="augmented",blocks,16)
    with open(os.devnull,"w") as sink, contextlib.redirect_stdout(sink):
        updated = fit(model,data,range(len(data)),recipe,seed=seed,epochs=epochs)
    names = {"proj_encoder.weight"} | {
        f"encoder.encoders.{block}.self_attn.linear_{key}.weight" for block in blocks for key in ("q","v")}
    require(set(updated)==names and all(torch.isfinite(t).all() for t in updated.values())
            and not any(m._forward_hooks for m in model.video.modules()),"Incomplete fit or leaked hook")
    return updated


def save(folder,name,updates,fit_rows,*,epochs=4,seed=42):
    path = folder/(name+".pt")
    overlay = dict(weights=updates,provenance="private_depth_v1", base_sha256=export.BASE_SHA256,
                   training_sha256=practice.identity(fit_rows),method=name,seed=seed,epochs=epochs)
    with path.open("xb") as f:
        torch.save(overlay,f)
    return path


def local_run(path, arms, *, epochs=4, seed=42, count=42):
    require(platform.system()=="Darwin" and platform.machine()=="arm64","Private Mac study only")
    from avsr import Recognizer
    from prime.verify_overnight import check
    check(export.BASE,export.BASE_SHA256)
    os.environ["LIPSYNC_MODEL"] = str(export.BASE.absolute())
    torch.set_num_threads(3)
    torch.set_num_interop_threads(1)
    folder = directory(path)
    fit, held = cohort()
    selected = {18:fit[:18],28:fit[:28],32:fit[:18]+fit[28:],42:fit}[count]
    start = monotonic()
    model = Recognizer(training=True)
    data = examples(model,selected,mirrored="augmented" in arms)
    print("Prepared",len(data),"training clips in",round(monotonic()-start,2),"seconds",flush=True)
    results = dict(fit_count=len(selected), passes=epochs, seed=seed, models={})
    for name in arms:
        start = monotonic()
        updated = learn(model,data,name,epochs,seed)
        elapsed = monotonic()-start
        save(folder,name,updated,selected,epochs=epochs,seed=seed)
        print(name, "fit seconds",round(elapsed,2),flush=True)
        del updated
        results["models"][name] = dict(fit_seconds=round(elapsed,2))
    del data,model
    # Finish all fits before replaying a single test clip. Each decoder
    # receives only numbered .gray files plus literal dummy references.
    for name in arms:
        output = folder/(name+".safetensors")
        with open(os.devnull,"w") as sink, contextlib.redirect_stdout(sink):
            export.export(folder/(name+".pt"), output)
            scores = field.replay(output,held)
        subsets=scores["cohorts"]
        results["models"][name].update(cohorts=subsets,
            errors=sum(row["raw"]["errors"] for row in subsets.values()),
            exact=sum(row["raw"]["exact"] for row in subsets.values()),
            words=sum(row["words"] for row in subsets.values()))
    with (folder/"scores.json").open("x") as f:
        json.dump(results,f,sort_keys=True,allow_nan=False)
    return results


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--offline-study",required=True,action="store_true")
    cli.add_argument("--output",type=Path,required=True)
    cli.add_argument("--arm",action="append",choices=("projection","attention","augmented"))
    cli.add_argument("--count",type=int,choices=(18,28,32,42),default=42)
    cli.add_argument("--epochs",type=int,choices=(4,12),default=4)
    cli.add_argument("--seed",type=int,choices=(42,7,77),default=42)
    args=cli.parse_args()
    print(json.dumps(local_run(args.output, args.arm or ["projection","attention"], epochs=args.epochs,
                               count=args.count,seed=args.seed), allow_nan=False))
