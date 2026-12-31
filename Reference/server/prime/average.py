"""Public development-only weight averaging. Does not access the locked test."""
import argparse
import hashlib
import json
import os
from pathlib import Path
from types import SimpleNamespace

import torch
import evaluate as ev


def best(key):
    entries=[json.loads(s) for s in Path(key+".ctc").read_text().splitlines() if s.startswith("{")]
    if len(entries)!=6 or not all(r["complete"] for r in entries):
        raise ValueError("Incomplete development run")
    return min(entries[1:], key=lambda r:(r["word_errors"],r["teacher_forced_joint_loss"]))


def combine(paths):
    packet=None
    for i,path in enumerate(paths):
        current=torch.load(path,map_location="cpu",weights_only=True)
        if not current["complete"] or any(not x.is_floating_point() for x in current["weights"].values()):
            raise ValueError("Invalid checkpoint")
        if not packet:
            packet=current
            continue
        if (any(current[k]!=packet[k] for k in ("base_sha256","dataset_sha256","layers","train_projection"))
                or current["weights"].keys()!=packet["weights"].keys()):
            raise ValueError("Incompatible members")
        for k,v in packet["weights"].items():
            x=current["weights"][k]
            if x.shape!=v.shape or not torch.isfinite(x).all():
                raise ValueError("Invalid parameter")
            v.lerp_(x,1/(i+1))
    return packet


@torch.inference_mode()
def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    cli.add_argument("--trials",nargs="+",required=True,choices=["multibase","multirisk","multiview"])
    args=cli.parse_args()
    if len(set(args.trials))!=len(args.trials) or len(args.trials)<2:
        cli.error("Pass two or three distinct trial names.")
    os.umask(0o077)
    torch.set_num_threads(2)
    os.environ["LIPSYNC_MODEL"]=str(Path("base.pth").resolve())
    scores=[best(k) for k in args.trials]
    paths=[Path(k)/f"epoch-{r['epoch']:03d}.pt" for k,r in zip(args.trials,scores,strict=True)]
    packet=combine(paths)
    with open("base.pth","rb") as f:
        if packet["base_sha256"]!=hashlib.file_digest(f,"sha256").hexdigest():
            raise ValueError("Incompatible base")
    from avsr import Recognizer
    model=Recognizer(training=True)
    expected=ev.ft.configure(model.video,SimpleNamespace(layers=packet["layers"],train_projection=True))
    if set(expected)!=set(packet["weights"]):
        raise ValueError("Incomplete parameter set")
    model.video.load_state_dict(packet["weights"],strict=False)
    model.video.to("cuda")
    cfg=SimpleNamespace(data=Path("dev"),device="cuda",limit=None,batch_size=6)
    batches,fingerprint=ev.cache_data(cfg,model)
    if not all(s["dataset_sha256"]==fingerprint for s in scores):
        raise ValueError("Mismatched development cohort")
    predictions=[]
    result=ev.score(model,batches,True,predictions)
    key="average"+str(len(paths))
    inputs=json.loads((cfg.data/"manifest.json").read_bytes())
    inputs.sort(key=lambda r:(cfg.data/(r["id"]+".gray")).stat().st_size)
    Path(key+".pred").write_text(json.dumps([dict(id=r["id"],text=p) for r,p in zip(inputs,predictions,strict=True)]))
    source=[str(p) for p in paths]
    result.update(members=source, best_single=min(s["word_errors"] for s in scores),
                  dataset_sha256=fingerprint)
    if result["word_errors"]<result["best_single"]:
        folder=Path(key)
        folder.mkdir(exist_ok=True)
        packet.update(members=source,epoch=1,loss=result["teacher_forced_joint_loss"])
        torch.save(packet,folder/"epoch-001.pt")
    print(json.dumps(result),flush=True)


if __name__=="__main__":
    main()
