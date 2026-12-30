"""Public cross-session and same-speaker silent negatives for visual phrase memory."""
import argparse
from collections import defaultdict
import json
import os
from pathlib import Path

INDEX="fc49a479914b8c27e10aed57f08bd5d595ec786cc0cf97e32246073e26518810"


def experiment(reader):
    import torch
    import open_memory as study
    import attention_eval
    from avsr import Recognizer
    from export_tuned import BASE_SHA256, apply_updates, load_updates
    torch.set_num_threads(1)
    index=Path("few/index.json")
    base=Path("base.pth")
    if study.digest(index)!=INDEX or study.digest(base)!=BASE_SHA256:
        raise ValueError("Unexpected inputs")
    grouped=defaultdict(lambda: ([], []))
    meta={}
    refs={}
    for r in json.loads(index.read_bytes()):
        k=Path(r["path"]).stem
        frames,rem=divmod(Path(r["path"]).stat().st_size,7744)
        if rem or not 5<=frames<=375 or k in refs:raise ValueError("Invalid video")
        meta[k]=dict(sha256=r["sha256"],frames=frames)
        refs[k]=r["reference"]
        group=r["view"] if r["cohort"]=="soni" else r["user"]
        grouped[group][int(r["role"]!="fit")].append(k)
    if len(grouped)!=26:raise ValueError("Incorrect groups")
    os.environ["LIPSYNC_MODEL"]=str(base)
    with torch.inference_mode():
        model=Recognizer(training=True)
        if reader=="mixed":
            prior=Path("prior.pt")
            if study.digest(prior)!=study.PRIOR:raise ValueError("Wrong model")
            apply_updates(model.video,load_updates(prior,base))
        model.video.eval().cuda()
        result={}
        for group,(samples,queries) in grouped.items():
            library=[refs[k] for k in samples]
            if set(library).intersection(refs[k] for k in queries):
                raise ValueError("Not a negative")
            result[group]=study.one_person(model,Path('few'),meta,samples,queries,library)
            print("control",group,len(queries),flush=True)
    Path(f"negatives-{reader}.json").write_text(json.dumps(result,allow_nan=False,separators=(",",":")))


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("reader",choices=["mixed","stock"])
    args=cli.parse_args()
    os.umask(0o077)
    experiment(args.reader)
