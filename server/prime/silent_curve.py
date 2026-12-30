"""Rank 16, four passes. Public SoniSpeech dose study or isolated Practice refit.

This worker never exports public speaker models. The private path requires
authorization and uses only the 28 or 160 training rows, with no evaluation bundle.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path

import torch
from personal_study import BASE, Recognizer, beam, fit, inputs
from export_tuned import apply_updates, load_updates

TAL_SHA = "f838b06eb4db0c507729111628f88adf3b59578129add2bfe4b0631e7dda4b1a"


POOLED_SHA = "26f08f49900e0b7ed4ea247e6876a7fdcdb53ce2eaa5d6893c1e4dfc29db96ce"


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


@torch.inference_mode()
def evaluate(model):
    rows, texts = inputs(model, Path("check"), expected=80, mirror=False)
    batches = [([row[:2] for row in rows[i:i+4]], texts[i:i+4]) for i in range(0, 80, 4)]
    choices = beam.predict(model, batches, 6)
    scores = beam.summarize(batches, choices)
    scores["by_session"] = [sum(beam.ev.word_errors(texts[i], choices[i][0]) for i in range(s,80,10))
                            for s in range(10)]
    return scores


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--public-curve", action="store_true")
    mode.add_argument("--authorized-practice", action="store_true")
    parser.add_argument("--base", required=True, choices=["stock", "tal", "pooled"])
    parser.add_argument("--size", type=int, choices=[0, 28, 32, 80, 160], required=True)
    args = parser.parse_args()
    if args.authorized_practice and (args.base not in ("tal","pooled") or args.size not in (28, 160) or Path("check").exists()):
        parser.error("Practice requires TaL, a full or quick training set and no evaluation data")
    if args.public_curve and (args.size == 28 or args.base == "pooled"):
        parser.error("The public study has no 28-clip arm")
    os.umask(0o077)
    stock = Path("base.pth")
    if digest(stock) != BASE:
        raise ValueError("Wrong stock model")
    os.environ["LIPSYNC_MODEL"] = str(stock)
    torch.set_num_threads(1)
    torch.set_float32_matmul_precision("high")
    model = Recognizer(training=True)
    encoder_sha = POOLED_SHA if args.base == "pooled" else TAL_SHA
    if args.base in ("tal","pooled"):
        tal = Path("tal.pt")
        if digest(tal) != encoder_sha:
            raise ValueError("Wrong multi-speaker checkpoint")
        apply_updates(model.video, load_updates(tal, stock))
    model.video.cuda()
    if args.size:
        expected = args.size if args.authorized_practice else 160
        rows, labels = inputs(model, Path("fit"), expected=expected, mirror=False)
        if len({tuple(r[1].tolist()) for r in rows}) != expected:
            raise ValueError("Duplicate training labels")
        recipe = ("rank16", .00125, False, (), 16)
        updates = fit(model, rows, range(args.size), recipe)
        apply_updates(model.video, updates)
        if args.authorized_practice:
            corpus = hashlib.sha256(b"".join(
                hashlib.sha256(label.encode()).digest()
                + hashlib.sha256(Path(f"fit/{i}.gray").read_bytes()).digest()
                for i, label in enumerate(labels))).hexdigest()
            if corpus != Path("fit/identity").read_text():
                raise ValueError("Invalid training population")
            with open("personal.pt", "xb") as out:
                torch.save(dict(base_sha256=BASE, encoder_sha256=encoder_sha, training_sha256=corpus,
                                weights={k: v.cpu() for k,v in updates.items()}), out)
            return
    print(json.dumps(dict(base=args.base, size=args.size, **evaluate(model))), flush=True)


if __name__ == "__main__":
    main()
