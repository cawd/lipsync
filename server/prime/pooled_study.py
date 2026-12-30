"""GPU-only public joint training and speaker-disjoint development scoring.

The training paths are the same TaL train, SoniSpeech train and auxiliary
voiced train manifests checked by pool_schedule.py. Never use this driver
to select checkpoints by test results or by performance on private messages.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parent
SPLIT = "a34291e09199e34ab77a83762a2c0a1e9bdac1b271cef80a5fc008e813b25104"
BASE = "fbf7cd70ff1c0e694b3030fb779dbb4570f04e4b841d62f9296c229e94878ddb"
# Each pass visits all 555 target clips. Keep optimizer and search fixed.
TRIALS = {
    "joint": ("public1248", 278, False),
    "shifted": ("public1248", 278, True),
    "voiced": ("auxiliary", 1000, True),
    "control": (None, 0, True),
}


TRANSFER = {
    # Stage two on silent video only, with a matched continuation control.
    "continue": (None, 0, []),
    "paired": (None, 0, ["--teacher", "paired"]),
    "selfview": (None, 0, ["--teacher", "selfview"]),
    "fresh": ("newclips", 785, []),
    "retime": (None, 0, ["--tempo"]),
    "style": (None, 0, ["--tempo", "--mix-style"]),
    # Separate run from stock with both sources, matched to the voiced recipe.
    "varied": ("auxiliary", 1000, ["--tempo", "--mix-style"]),
}
PUBLIC_PRIOR = "26f08f49900e0b7ed4ea247e6876a7fdcdb53ce2eaa5d6893c1e4dfc29db96ce"


def run(key):
    os.umask(0o077)
    if key in TRANSFER:
        source, count, flags = TRANSFER[key]
        shifted = True
    else:
        source, count, shifted = TRIALS[key]
        flags = []
    resume = key in TRANSFER and key != "varied"
    with open("base.pth","rb") as stream:
        if hashlib.file_digest(stream,"sha256").hexdigest() != BASE:
            raise ValueError("Wrong base checkpoint")
    options = ["--public-data-only","--base","base.pth","--batch-size","6"]
    def command(name, *args):
        return [sys.executable,"-u","-B",str(ROOT/(name+".py")),*options,*args]
    train = command("finetune","--device","cuda","--data","train","--output",key,
                    "--layers","all","--train-projection","--augment","--lr","0.000004" if resume else "0.000013",
                    "--log-every","10","--epochs","5","--threads","1","--max-seconds","1250")
    train.extend(flags)
    if resume:
        train.extend(["--init-public","prior.pt","--init-sha256",PUBLIC_PRIOR])
    if source:
        rows=json.loads((Path(source)/"manifest.json").read_bytes())
        if source == "public1248" and len(rows)!=1248:
            raise ValueError("Incomplete SoniSpeech")
        train.extend(["--auxiliary",source,"--aux-per-epoch",str(min(count, len(rows)))])
    if shifted:
        train.append("--shift")
    with open(key+".jsonl","x") as out:
        subprocess.run(train, check=True, stdout=out)
    if json.loads(Path(key+".jsonl").read_text().splitlines()[-1])["event"]!="done":
        raise RuntimeError("Training did not finish")
    output = subprocess.check_output(command("evaluate","--data","dev","--run",key,"--device","cuda",
                                             "--loss","--predictions"),text=True)
    scores=[json.loads(line) for line in output.splitlines() if line.startswith("{")]
    if [s["epoch"] for s in scores] != list(range(6)) or any(
            not s["complete"] or s["dataset_sha256"]!=SPLIT or s["words"]!=761 or s["clips"]!=97
            for s in scores):
        raise ValueError("Wrong validation data or missing scores")
    best=min(scores[1:],key=lambda x:(x["word_errors"],x["teacher_forced_joint_loss"]))
    for s in scores:
        predictions=s.pop("predictions")
        if s is best:
            Path(f"{key}-epoch{s['epoch']}.pred").write_text(json.dumps(predictions))
    Path(key+".ctc").write_text("".join(json.dumps(s)+"\n" for s in scores))
    print(json.dumps(best),flush=True)
    with open(key+".beam","x") as out:
        subprocess.run(command("attention_eval","--data","dev","--width","6","--checkpoint",
                               f"{key}/epoch-{best['epoch']:03d}.pt"),stdout=out,check=True)
    results = [json.loads(line) for line in Path(key+".beam").read_text().splitlines() if line.startswith("{")]
    if len(results)!=2 or any(r["digest"]!=SPLIT or r["clips"]!=97 for r in results):
        raise ValueError("Incomplete attention evaluation")
    print(json.dumps(results[1]),flush=True)


if __name__=="__main__":
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--public-data-only", required=True, action="store_true")
    ap.add_argument("trial",choices=list(TRIALS) + list(TRANSFER))
    run(ap.parse_args().trial)
