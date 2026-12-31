"""Does the strong USR 2.0 visual encoder also benefit from the voiced mixture?

The first four tranches reproduce the 555+1000 schedule of the mixed reader.
Keep the full USR decoder frozen and test only the pre-selected fourth epoch.
No reuse of the silent-only fit, no changes based on regression scores.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import time

import torch

if __package__:
    from . import usr_adapt as study, pool_schedule
else:
    import usr_adapt as study
    import pool_schedule

AUX = "72631c53f897355fd4ee75b9be1ebb3bbf01320f9618e83672391da3a8a6e813"
# Fresh decoding via PyAV 16.0.1. Same published prompt selection and speaker counts,
# different pixel digest from the older worker. Treat as a new training cohort.
COMBINED = "fe35ecabcce799324e14814c7012d9a1a4eb2a18bdca84c5755387a37fe6eb42"
EPOCHS, QUOTA = 4,1000
ev = study.ev


def prepare(ids):
    primary = study.train_rows(ids)
    folder = Path("auxiliary")
    if (folder.is_symlink() or not folder.is_dir()
            or hashlib.sha256((folder/"manifest.json").read_bytes()).hexdigest()!=AUX):
        raise ValueError("Missing 5k spoken cohort")
    pool_schedule.validate_sources(Path("train"),folder)
    records, digest = ev.read_inputs(folder,None)
    if len(records)!=5000 or hashlib.sha256((study.TRAIN+digest).encode()).hexdigest()!=COMBINED:
        raise ValueError("Incorrect auxiliary cohort")
    extra = []
    for path, sha, text in records:
        length = path.stat().st_size // (88*88)
        tokens = torch.tensor(study.encode_text(text,ids))
        if not len(tokens) or len(tokens)+int(tokens[1:].eq(tokens[:-1]).sum()) > length:
            raise ValueError("Unalignable labels")
        extra.append((length,path,sha,tokens))
    return primary, extra


def curriculum(primary,extra):
    rows = sorted(primary+extra,key=lambda x:x[0])
    by_path = {r[1]:i for i,r in enumerate(rows)}
    if len(by_path)!=5555 or len(primary)!=555 or len(extra)!=5000:
        raise ValueError("Expected disjoint public training examples")
    def schedule(records):
        if len(records)!=len(rows):
            raise ValueError("Unpaired cached data")
        plan = []
        for epoch in range(1,EPOCHS+1):
            chosen = pool_schedule.epoch_rows(primary,extra,epoch,study.SEED,QUOTA)
            indices = sorted(by_path[r[1]] for r in chosen)
            if len(indices)!=1555 or len(set(indices))!=len(indices):
                raise ValueError("Duplicate training examples")
            plan.append(list(study.groups([records[i] for i in indices])))
        return plan
    return rows, schedule


def run(seconds):
    torch.set_num_threads(1)
    torch.manual_seed(study.SEED)
    torch.backends.cuda.matmul.allow_tf32 = False
    torch.backends.cudnn.allow_tf32 = False
    if not torch.cuda.is_available() or not torch.cuda.is_bf16_supported():
        raise RuntimeError("Requires CUDA and BF16")
    tokens = ev.token_list(ev.obtain(Path("usr-vocab.txt"),ev.VOCAB,False))
    rows, plan = curriculum(*prepare(study.vocabulary(tokens)))
    model = ev.usr_model.load_verified(ev.obtain(Path("usr-huge.pth"),ev.HUGE,False),"cuda")
    start = time.monotonic()
    params, updates = study.fit(model,rows,start+seconds,curriculum=plan)
    scores = study.evaluate(model,tokens,'dev')
    passed = study.qualifies(scores)
    recipe = dict(model=ev.HUGE[2],train=COMBINED,seed=study.SEED,epochs=EPOCHS,silent=555,
                  quota=QUOTA,updates=updates,tokenizer=study.SCORE_SHA,lr=study.LR)
    decision = dict(recipe=recipe,dev=ev.SPLITS["dev"][0],scores=scores,passed=passed)
    if passed:
        # The reader is large. Save the training update only for a dev win.
        path = Path("usrmixed.pt")
        with ev.ft.atomic_writer(path) as f:
            torch.save(dict(recipe=recipe,weights={k:p.detach().cpu().half() for k,p in params.items()}),f)
        with path.open('rb') as f:
            decision['fp16']=hashlib.file_digest(f,'sha256').hexdigest()
    ev.log("decision",**decision)
    Path("usrmixed.json").write_text(json.dumps(decision,allow_nan=False))
    if passed:
        result = study.evaluate(model,tokens,'test')
        ev.log("regression",scores=result)
        Path("usrmixed-test.json").write_text(json.dumps(result,allow_nan=False))


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--public-data-only',required=True,action='store_true')
    parser.add_argument('--seconds',type=int,default=455,choices=range(60,541),metavar="N")
    os.umask(0o077)
    run(parser.parse_args().seconds)
