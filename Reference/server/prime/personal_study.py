"""Single-speaker cross-validation in a disposable GPU workspace.

Input is 18 ordered training prompts plus 14 earlier corrections. Never place
selection or later-session videos in the workspace. Only aggregate logs and
the replacement tensors of the winning refit leave this process.
"""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import random
import sys

import torch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import attention_eval as beam
import finetune as ft
from avsr import Recognizer, ProjectionAdapter
from samples import validate_frames

BASE = "fbf7cd70ff1c0e694b3030fb779dbb4570f04e4b841d62f9296c229e94878ddb"
# name, projection rate, augment, attention blocks, projection rank
RECIPES = [
    ("personal", .0015, False, (), 8),
    ("mirror", .0015, True, (), 8),
    ("early", .001, False, (0, 1), 8),
    ("middle", .001, False, (4, 5), 8),
    ("mixed", .001, True, (0, 1, 4, 5), 8),
    ("wide", .001, False, (), 32),
    ("half", .00125, False, (), 16),
    ("steady", .0007, False, (), 32),
    ("double", .0007, False, (), 64),
    ("wideview", .001, True, (), 32),
]


def folds():
    # The Mac packed slots 0,1,2,4,5,6,... in order. Hold one of three
    # positions across all lighting blocks, keeping corrections training-only.
    for k in range(3):
        test = list(range(k, 18, 3))
        yield [i for i in range(32) if i not in test], test


@torch.no_grad()
def inputs(model, root, *, expected=32, mirror=True):
    texts = json.loads((root / "targets.json").read_bytes())
    if len(texts) != expected:
        raise ValueError("Wrong number of clips")
    labels = [model.labels(t) for t in texts]
    ids = [tuple(y.tolist()) for y in labels]
    if len(set(ids[:18])) != 18 or set(ids[:18]) & set(ids[18:]):
        raise ValueError("Repeated calibration target")
    entries = []
    for i, y in enumerate(labels):
        file = root / f"{i}.gray"
        pixels = file.read_bytes()
        validate_frames(pixels)
        count = len(pixels) // (88 * 88)
        if not len(y) or len(y) + int((y[1:] == y[:-1]).sum()) > count:
            raise ValueError("Invalid alignment")
        entries.append((count, file, hashlib.sha256(pixels).digest(), y))
    if len({e[2] for e in entries}) != len(entries):
        raise ValueError("Duplicate recording")
    rows = []
    for j in range(0, expected, 4):
        group = entries[j:j+4]
        original = ft.frontend(model.video, group, "cuda")
        flipped = ft.frontend(model.video, group, "cuda", mirror=True) if mirror else original
        for x, alt, (n, _, _, y) in zip(original, flipped, group, strict=True):
            rows.append((x[:n].clone(), y.cuda(), alt[:n].clone()))
    return rows, texts


def fit(model, rows, train, recipe, *, seed=42, epochs=4, paired_objective=None):
    name, rate, augment, blocks, rank = recipe
    if augment and paired_objective is not None:
        raise ValueError("Paired inputs must share a time axis")
    torch.manual_seed(seed)
    order, views = random.Random(seed), random.Random(seed+1)
    video = model.video
    layers = {"proj_encoder": (video.proj_encoder, rank)}
    for i in blocks:
        for name_ in ("linear_q", "linear_v"):
            path = f"encoder.encoders.{i}.self_attn.{name_}"
            layers[path] = (video.get_submodule(path), 4)
    updates, hooks, groups = {}, [], []
    try:
        for key, (layer, r) in layers.items():
            delta = ProjectionAdapter(layer, rank=r).to(layer.weight.device)
            hooks.append(layer.register_forward_hook(
                lambda _, args, result, d=delta: result + d(args[0])))
            updates[key + ".weight"] = (layer, delta)
            groups.append(dict(params=list(delta.parameters()), lr=rate if key == "proj_encoder" else .00025))
        optimizer = torch.optim.AdamW(groups, fused=video.proj_encoder.weight.is_cuda)
        params = [p for g in groups for p in g["params"]]
        indices = list(train)
        for epoch in range(epochs):
            order.shuffle(indices)
            total = 0.
            for index in indices:
                row = rows[index]
                sample = ft.augmented_record(row, views) if augment else row[:2]
                optimizer.zero_grad(set_to_none=True)
                loss = (ft.joint_loss(video, [sample]) if paired_objective is None
                        else paired_objective(video, row))
                loss.backward()
                torch.nn.utils.clip_grad_norm_(params, 1., error_if_nonfinite=True)
                optimizer.step()
                total += float(loss.detach())
            print(json.dumps(dict(recipe=name, epoch=epoch+1, loss=total/len(train))), flush=True)
        return {k: layer.weight.detach() + d.up.weight.detach() @ d.down.weight.detach()
                for k, (layer, d) in updates.items()}
    finally:
        for handle in hooks:
            handle.remove()


@torch.inference_mode()
def validate(model, rows, texts, test, weights):
    parameters = dict(model.video.named_parameters())
    original = {k: parameters[k].clone() for k in weights}
    try:
        for key, value in weights.items():
            parameters[key].copy_(value)
        batches = [([rows[i][:2] for i in test], [texts[i] for i in test])]
        return beam.summarize(batches, beam.predict(model, batches, 6))
    finally:
        for key, value in original.items():
            parameters[key].copy_(value)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--authorized-personal-study", required=True, action="store_true")
    parser.add_argument("--recipe", choices=[r[0] for r in RECIPES],
                        help="Run one independent worker and export its refit.")
    args = parser.parse_args()
    os.umask(0o077)
    with open("base.pth", "rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != BASE:
            raise ValueError("Wrong stock model")
    os.environ["LIPSYNC_MODEL"] = "base.pth"
    torch.set_num_threads(1)
    torch.set_float32_matmul_precision("high")
    model = Recognizer(training=True)
    model.video.cuda()
    rows, texts = inputs(model, Path("holds"))
    scores = {}
    recipes = [r for r in RECIPES if not args.recipe or r[0] == args.recipe]
    for recipe in recipes if args.recipe else [None, *recipes]:
        key = recipe[0] if recipe else "stock"
        totals = Counter()
        for fold, (train, test) in enumerate(folds()):
            print(json.dumps(dict(method=key, fold=fold)), flush=True)
            trial = fit(model, rows, train, recipe) if recipe else {}
            metrics = validate(model, rows, texts, test, trial)
            totals.update(metrics)
            print(json.dumps(dict(fold=fold, result=metrics)), flush=True)
        totals["reward"] /= 3
        print(json.dumps(dict(method=key, total=totals)), flush=True)
        scores[key] = totals
    winner = min(recipes, key=lambda r: (scores[r[0]]["errors"], -scores[r[0]]["exact"]))
    weights = fit(model, rows, list(range(32)), winner)
    packet = dict(base_sha256=BASE, weights={k: v.cpu() for k, v in weights.items()})
    torch.save(packet, f"{args.recipe}.pt" if args.recipe else "selected.pt")
    print(json.dumps(dict(selected=winner[0], complete=True)), flush=True)


if __name__ == "__main__":
    main()
