"""Independent public silent check. Score tracking failures as empty predictions.

No prompt list is provided to inference. Only score a preselected checkpoint.
This evaluation uses nominal published prompts, not per-take transcriptions.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re


def cohort(folder):
    rows = json.loads((folder/"manifest.json").read_bytes())
    valid = json.loads((folder/"valid.json").read_bytes())
    mapping = {r["id"]:r["reference"] for r in rows}
    ids = {r["id"] for r in valid}
    if (len(mapping)!=867 or len(mapping)!=len(rows) or len(ids)!=len(valid) or not ids
            or any(not re.fullmatch(r"liptype_p\d{2}_v(?:07|10)_ph\d{2}_[0-9a-f]{10}", k) for k in mapping)
            or any(mapping.get(r["id"]) != r["reference"] for r in valid)
            or ids != {f.stem for f in folder.glob("*.gray")}):
        raise ValueError("Incomplete LipType population or mislabeled valid subset")
    return mapping, ids


def main(folder, checkpoint, frontend_decision=None, motion_decision=None):
    import torch
    import attention_eval as beam
    import evaluate as ev
    from avsr import Recognizer
    from export_tuned import BASE_SHA256, apply_updates, load_updates
    refs, ids = cohort(folder)
    base = Path("base.pth")
    with base.open("rb") as f:
        if hashlib.file_digest(f,"sha256").hexdigest()!=BASE_SHA256:
            raise ValueError("Incorrect base weights")
    os.environ["LIPSYNC_MODEL"]=str(base)
    torch.set_num_threads(1)
    with torch.inference_mode():
        model=Recognizer(training=True)
        model.video.eval().cuda()
        if checkpoint:
            apply_updates(model.video,load_updates(checkpoint,base))
        if frontend_decision:
            import frontend_study as study
            decision = json.loads(frontend_decision.read_bytes())
            name = study.choose(decision["scores"])
            if (not name or name != decision["winner"] or not checkpoint
                    or study.paired.digest(checkpoint) != study.paired.PUBLIC_PRIOR):
                raise ValueError("Only the frozen frontend winner may use this check")
            packet = frontend_decision.parent / (name + ".pt")
            if study.paired.digest(packet) != decision["sha256"]:
                raise ValueError("Frontend weights changed after selection")
            study.restore(model.video, packet, name)
        if motion_decision:
            import motion_study as motion
            decision = json.loads(motion_decision.read_bytes())
            name = motion.select(decision["scores"])
            if (not name or name != decision["winner"] or name != decision["trial"] or not checkpoint
                    or motion.paired.digest(checkpoint) != motion.paired.PUBLIC_PRIOR):
                raise ValueError("Use only the selected public motion trial")
            motion.restore(model,name,decision["digest"])
        paths=sorted((folder/(k+".gray") for k in ids),key=lambda p:(p.stat().st_size,p.name))
        predictions={}
        seen=set()
        for offset in range(0,len(paths),8):
            batch=paths[offset:offset+8]
            chunk=[]
            for p in batch:
                data=p.read_bytes()
                ev.ft.validate_frames(data)
                digest=hashlib.sha256(data).digest()
                if digest in seen:
                    raise ValueError("Duplicate video")
                seen.add(digest)
                chunk.append((len(data)//7744,p,digest,None))
            features=ev.ft.frontend(model.video,chunk,"cuda")
            items=[(x[:r[0]],None) for x,r in zip(features,chunk,strict=True)]
            hypotheses=beam.predict(model,[(items,[])],6)
            predictions.update({p.stem:answers for p,answers in zip(batch,hypotheses,strict=True)})
            if offset%80 == 0:
                print(json.dumps(dict(processed=len(predictions))),flush=True)
        if set(predictions)!=ids:
            raise ValueError("Missing predictions")
    def score(keys):
        errors=words=exact=best=0
        for k in keys:
            reference=refs[k]
            wordcosts=[ev.word_errors(reference,h) for h in predictions.get(k,[""])]
            words+=len(ev.words(reference))
            errors+=wordcosts[0]
            best+=min(wordcosts)
            exact+=wordcosts[0]==0
        return dict(clips=len(keys),words=words,errors=errors,best3=best,exact=exact)
    result = dict(checkpoint=str(checkpoint or "stock"),all=score(refs),tracked=score(ids),
                          everyday=score([k for k in refs if "_v10_" in k]),
                          lrs=score([k for k in refs if "_v07_" in k]),
                  people=len({k.split("_")[1] for k in refs}))
    if frontend_decision:
        result.update(frontend=name, frontend_sha256=decision["sha256"])
    if motion_decision:
        result.update(motion=name, motion_sha256=decision["digest"])
    print(json.dumps(result),flush=True)


if __name__=="__main__":
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--public-data-only",action="store_true",required=True)
    ap.add_argument("--root",type=Path,default=Path("liptype"))
    ap.add_argument("--checkpoint",type=Path)
    options=ap.add_mutually_exclusive_group()
    options.add_argument("--frontend-decision",type=Path)
    options.add_argument("--motion-decision",type=Path)
    args=ap.parse_args()
    main(args.root,args.checkpoint,args.frontend_decision,args.motion_decision)
