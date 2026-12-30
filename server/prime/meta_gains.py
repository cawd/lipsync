"""Learn how strongly to apply an update from four silent examples on public stock only.

Each source speaker contributes one isolated adaptation and one later loss.
The trainable parameters are four bounded scalars, or one in the tied control.
No derivative through Adam or second-order CTC is needed. Target support and
labels never enter this experiment until the learned gains have been frozen.
"""
import argparse
from contextlib import contextmanager, redirect_stdout
from collections import defaultdict
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import random
import time

import torch
import torch.nn.functional as F

if __package__:
    from . import clean_panel as panel
else:
    import clean_panel as panel

prior, require, depth = panel.prior, panel.require, panel.depth
KEYS = panel.QV | {depth.PROJECTION}
TRAIN = dict(plan=prior.PLAN, base=prior.BASE, sources=53, examples=4, queries=4,
             episodes="3c4bba4189636e825fc6feb9b011d4ecf08e7ace5e77c47020cde1112a9f15a1",
             updates=16, order="ascending ID", passes=4, seed=42,
             lr=.05, regularizer=.01, groups=[0,4,8,12], algorithm="detached-v1")


def episodes(rows):
    """One balanced episode per speaker. Discard tails and never pad with another person."""
    users = defaultdict(list)
    require(len(rows) == len(prior.phrases(rows)) == len({r["id"] for r in rows})
            == len({r["sha256"] for r in rows}), "Repeated source")
    for row in rows:
        user = prior.user(row)
        require(row["id"].endswith("_sil") and row["reference"].strip(), "Expected silent source")
        users[user].append(dict(row, path=f"silent/{row['id']}.gray", user=user))
    result = []
    for _, items in sorted(users.items()):
        items.sort(key=lambda r:r["id"])
        if len(items) >= 8:
            result.append(([dict(r, role="fit") for r in items[:4]], items[4:8]))
    return result


def group(key):
    require(key in KEYS, "Unexpected gain key")
    return 0 if key == depth.PROJECTION else 1 + int(key.split(".")[2]) // 4


def delta(video, packet):
    params = dict(video.named_parameters())
    require(packet.keys() == KEYS, "Expected 25 trained visual weights")
    return {k: value.detach() - params[k].detach() for k, value in packet.items()}


def strengths(theta):
    require(theta.ndim == 1 and len(theta) in (1,4), "Invalid gain shape")
    return (2 * theta.sigmoid()).expand(4)


@contextmanager
def modulate(video, change, gains):
    """Keep linear weights frozen and backpropagate only to scalar gains."""
    require(change.keys() == KEYS and gains.shape == (4,), "Incomplete gain packet")
    handles = []
    try:
        for key, shift in change.items():
            layer = video.get_submodule(key.removesuffix(".weight"))
            require(not layer.weight.requires_grad and not shift.requires_grad
                    and not layer._forward_hooks and layer.weight.shape == shift.shape,
                    "Expected an unchanged frozen base")
            handles.append(layer.register_forward_hook(
                lambda _, xs, out, d=shift, i=group(key): out + gains[i] * F.linear(xs[0], d)))
        yield
    finally:
        for hook in handles:
            hook.remove()


def fold(video, change, factors):
    require(len(factors) == 4 and all(type(x) is float and 0 < x < 2 for x in factors)
            and change.keys() == KEYS, "Invalid gains or update")
    base = dict(video.named_parameters())
    return {k:base[k].detach() + factors[group(k)] * d for k,d in change.items()}


def prepare(model, source):
    result = []
    start = time.monotonic()
    for support, query in source:
        with open(os.devnull, "w") as sink, redirect_stdout(sink):
            packet = panel.fit_one(model, support, attention_only=True)["attention"]
        cache = panel.few.features(model, query)
        batch = []
        for row in query:
            x = cache[row["path"]]
            y = model.labels(row["reference"]).to(x.device)
            require(len(x) >= len(y) + int((y[1:] == y[:-1]).sum()) and len(y) > 0
                    and not x.requires_grad, "Bad query alignment")
            batch.append((x, y))
        result.append((delta(model.video, packet), batch))
        if len(result) % 5 == 0 or len(result) in (3, len(source)):
            print(f"Prepared {len(result)} of {len(source)} episodes in {time.monotonic()-start:.2f}s", flush=True)
    return result


def learn(video, episodes, width, objective=depth.ft.joint_loss):
    require(not video.training and not any(p.requires_grad for p in video.parameters()),
            "Expected a frozen reader")
    theta = torch.zeros(width, device=video.proj_encoder.weight.device, requires_grad=True)
    opt = torch.optim.Adam([theta], lr=TRAIN["lr"])
    rng, order = random.Random(TRAIN["seed"]), list(range(len(episodes)))
    history = []
    for epoch in range(TRAIN["passes"]):
        rng.shuffle(order)
        total = 0.
        for i in order:
            change, query = episodes[i]
            opt.zero_grad(set_to_none=True)
            gains = strengths(theta)
            with modulate(video, change, gains):
                cost = objective(video, query)
                loss = cost + TRAIN["regularizer"] * (gains-1).square().mean()
                loss.backward()
            torch.nn.utils.clip_grad_norm_([theta], 1., error_if_nonfinite=True)
            opt.step()
            total += float(cost.detach())
        step = dict(epoch=epoch+1, loss=total / len(order), gains=strengths(theta).detach().tolist())
        history.append(step)
        print(json.dumps(dict(width=width, **step)), flush=True)
    return history


def train():
    plan = prior.read_plan(Path.cwd())
    prior.approved(plan, "all")
    rows = prior.scan(Path("silent"), plan["silent"], prior.SILENT_NOTICE, set(plan["excluded_crop_hashes"]))
    source = episodes(rows)
    ids = [[r["id"] for r in support+later] for support, later in source]
    require(len(rows) == 455 and len(source) == TRAIN["sources"]
            and prior.digest(prior.encode(ids)) == TRAIN["episodes"], "Unexpected source population")
    model = panel.day.stock()
    bank = prepare(model, source)
    return dict(plan=TRAIN, tied=learn(model.video, bank, 1), grouped=learn(model.video, bank, 4))


def verify_gains(path, pin):
    result = json.loads(prior.checked(path, pin))
    require(set(result) == {"plan","tied","grouped"} and result["plan"] == TRAIN, "Wrong gain run")
    for name in ("tied","grouped"):
        history = result[name]
        require(len(history) == TRAIN["passes"] and all(
            x["epoch"] == n and 0 <= x["loss"] < math.inf and len(x["gains"]) == 4
            and all(type(g) is float and 0 < g < 2 for g in x["gains"])
            and (name != "tied" or len(set(x["gains"])) == 1)
            for n, x in enumerate(history, 1)), "Incomplete or invalid gains")
    return {k: result[k][-1]["gains"] for k in ("tied", "grouped")}


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--output", type=Path, required=True)
    args = cli.parse_args()
    require(torch.cuda.is_available() and not args.output.exists(), "Use a fresh public GPU directory")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    raw = prior.encode(train())
    with args.output.open("xb") as f:
        f.write(raw)
    pin = sha256(raw).hexdigest()
    print(pin, verify_gains(args.output, pin), flush=True)
