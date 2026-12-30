"""Run a bounded public TaL study on a GPU and evaluate a single locked checkpoint.

The workspace contains base.pth and speaker_split.py outputs unpacked in
train/, dev/ and test/. Keep trial directories separate from previous studies.
"""
import argparse
from collections import defaultdict
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time

import torch
import evaluate as ev
from speaker_split import normalized, speaker

ROOT = Path(__file__).resolve().parent
TRIALS = {
    "multibase": ["--lr", "0.000010"],
    "multirisk": ["--lr", "0.000010", "--word-risk", "0.25"],
    "multiview": ["--lr", "0.000013", "--augment"],
}
EPOCHS = 5


def write_json(name, data):
    tmp = Path(name + ".tmp")
    tmp.write_text(json.dumps(data))
    tmp.replace(name)


def audit(train):
    users, prompts, videos = set(), set(), set()
    for path, count, people in [(train, 555, 58), (Path("dev"),97,12), (Path("test"),101,12)]:
        rows = json.loads((path/"manifest.json").read_bytes())
        group = {speaker(r["id"]) for r in rows}
        phrases = {normalized(r["reference"]) for r in rows}
        if len(rows)!=count or len(group)!=people or users & group or prompts & phrases:
            raise ValueError("Speaker or reference partition mismatch")
        users.update(group)
        prompts.update(phrases)
        for row in rows:
            digest = hashlib.sha256((path/(row["id"]+".gray")).read_bytes()).digest()
            if digest in videos:
                raise ValueError("Duplicate video")
            videos.add(digest)


def train_and_score(key, train, batch):
    common = ["--public-data-only","--base","base.pth","--device","cuda","--batch-size",str(batch)]
    with open(key+".jsonl","x") as log:
        subprocess.run([sys.executable,"-u",str(ROOT/"finetune.py"),*common,
                        "--data",str(train),"--output",key,"--layers","all","--train-projection",
                        "--epochs",str(EPOCHS),"--log-every","2","--max-seconds","420",
                        *TRIALS[key]],stdout=log,check=True)
    if json.loads(Path(key+".jsonl").read_text().splitlines()[-1])["event"]!="done":
        raise RuntimeError("Trial time limit")
    result = subprocess.check_output([sys.executable,"-u",str(ROOT/"evaluate.py"),*common,
                                      "--data","dev","--run",key,"--loss","--predictions"],text=True)
    scores = [json.loads(line) for line in result.splitlines() if line.startswith("{")]
    if [x["epoch"] for x in scores]!=list(range(EPOCHS+1)):
        raise ValueError("Incomplete validation")
    for score in scores:
        write_json(f"{key}-epoch{score['epoch']}.pred",score.pop("predictions"))
    Path(key+".ctc").write_text("".join(json.dumps(score)+"\n" for score in scores))
    return scores


@torch.inference_mode()
def compare(checkpoint, batch, name):
    from avsr import Recognizer
    from types import SimpleNamespace
    args = SimpleNamespace(data=Path("test"), device="cuda", limit=None, batch_size=batch)
    model = Recognizer(training=True)
    model.video.to("cuda")
    batches, test_hash = ev.cache_data(args, model)
    packet = torch.load(checkpoint,map_location="cpu",weights_only=True)
    with open("base.pth","rb") as f:
        if (not packet["complete"] or packet["dataset_sha256"]==test_hash or
                packet["base_sha256"]!=hashlib.file_digest(f,"sha256").hexdigest()):
            raise ValueError("Invalid checkpoint")
    original, tuned = [], []
    stock = ev.score(model,batches,False,original)
    expected = ev.ft.configure(model.video, SimpleNamespace(layers=packet["layers"],
                                                             train_projection=packet["train_projection"]))
    if set(packet["weights"])!=set(expected):
        raise ValueError("Wrong checkpoint architecture")
    model.video.load_state_dict(packet["weights"],strict=False)
    trial = ev.score(model,batches,False,tuned)
    labels = json.loads((args.data/"manifest.json").read_bytes())
    labels.sort(key=lambda r:(args.data/(r["id"]+".gray")).stat().st_size)
    improved = hurt = 0
    units = defaultdict(lambda:[0,0])
    for row,a,b in zip(labels,original,tuned,strict=True):
        ref = row["reference"]
        delta = ev.word_errors(ref,b)-ev.word_errors(ref,a)
        improved += int(delta<0)
        hurt += int(delta>0)
        unit = units[speaker(row["id"])]
        unit[0] += len(ev.words(ref))
        unit[1] += delta
    blocks = torch.tensor(list(units.values()), dtype=torch.float64)
    draws = torch.randint(len(blocks),(4000,len(blocks)),generator=torch.Generator().manual_seed(42))
    counts, diffs = blocks[draws].sum(1).unbind(1)
    bounds = torch.quantile(100*diffs/counts,torch.tensor([.025,.975],dtype=torch.float64))
    return dict(name=name, clips=stock["clips"], words=stock["words"], speakers=len(units),
                improved=improved,hurt=hurt, stock=stock["word_errors"],trial=trial["word_errors"],
                stockExact=stock["exact"],trialExact=trial["exact"],deltaWER95PP=bounds.tolist(),
                decoder="greedy_ctc",dataset_sha256=test_hash)


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    cli.add_argument("--train",type=Path,default=Path("train"))
    cli.add_argument("--batch-size",type=int,default=6)
    args=cli.parse_args()
    os.umask(0o077)
    torch.set_num_threads(2)
    os.environ["LIPSYNC_MODEL"]=str(Path("base.pth").resolve())
    audit(args.train)
    start=time.monotonic()
    candidates=[]
    baseline=None
    for key in TRIALS:
        print("Starting",key,flush=True)
        scores=train_and_score(key,args.train,args.batch_size)
        current=tuple(scores[0][k] for k in ("dataset_sha256","word_errors","words","clips"))
        if baseline and current!=baseline:
            raise ValueError("Inconsistent validation baseline")
        baseline=current
        candidates.extend((s["word_errors"],s["teacher_forced_joint_loss"],key,s["epoch"]) for s in scores[1:])
        print("Validated",key,[s["word_errors"] for s in scores],flush=True)
    edits, loss, key, epoch=min(candidates)
    checkpoint=Path(key)/f"epoch-{epoch:03d}.pt"
    with checkpoint.open("rb") as f:
        sha=hashlib.file_digest(f,"sha256").hexdigest()
    write_json("multi-selection.json",dict(key=key,epoch=epoch,sha256=sha,errors=edits,loss=loss))
    result=compare(checkpoint,args.batch_size,f"{key} · Epoch {epoch}")
    write_json("multi-test.json",result)
    print("Complete",round(time.monotonic()-start,2),flush=True)


if __name__=="__main__":
    main()
