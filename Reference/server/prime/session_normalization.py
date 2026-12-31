"""Two fixed, inference-cost-neutral 24-example adaptation challenges.

From the public short_transfer workspace, one experiment per process:
    python -Bu prime/session_normalization.py --public-data-only moments
    python -Bu prime/session_normalization.py --public-data-only average

Only the 24 enrollment recordings from SoniSpeech are used for updates.
Moments draws on Li et al., https://arxiv.org/abs/1603.04779. It pools
activation moments without padding, mixing 25% enrollment with the frozen
population. Average uses three independently ordered projection fits.
No candidate selection, reader exports, or on-device training here.
"""
import argparse
import json
import os
from pathlib import Path
import random
import time

import torch

if __package__:
    from . import short_transfer as short
else:
    import short_transfer as short

session, few = short.session, short.few
MIX = .25


def combine(mean, variance, observed_mean, observed_variance, amount=MIX):
    difference = observed_mean - mean
    mixed = mean + amount * difference
    # The two sources can have different means, even at equal variance.
    var = ((1-amount) * variance + amount * observed_variance
           + amount * (1-amount) * difference.square())
    return mixed, var


@torch.no_grad()
def collect(frontend, passes):
    """Hooks observe only incoming channels. No dropout or batch updates."""
    if any(module.training for module in frontend.modules()):
        raise ValueError("Reader must be frozen in eval mode")
    sums, hooks = {}, []

    def add(layer, args):
        signal = args[0]
        axes = (0, *range(2, signal.ndim))
        var, mean = torch.var_mean(signal.float(), dim=axes, correction=0)
        n = signal.numel() // signal.shape[1]
        m, v, count = sums.get(layer, (0., 0., 0))
        sums[layer] = (m + n*mean.double(), v + n*(var.double() + mean.double().square()), count + n)

    try:
        for layer in frontend.modules():
            if isinstance(layer, (torch.nn.BatchNorm2d, torch.nn.BatchNorm3d)):
                if not layer.track_running_stats:
                    raise ValueError("Expected fixed source statistics")
                hooks.append(layer.register_forward_pre_hook(add))
        passes()
    finally:
        for hook in hooks:
            hook.remove()
    if not sums or len(sums) != len(hooks):
        raise ValueError("Missing visual activations")
    replacements = []
    for layer, (first, second, n) in sums.items():
        mean = first / n
        variance = (second / n - mean.square()).clamp_min(0)
        mu, var = combine(layer.running_mean.double(), layer.running_var.double(), mean, variance)
        if not torch.isfinite(mu).all() or not torch.isfinite(var).all() or not (var > 0).all():
            raise ValueError("Unusable target moments")
        replacements.append((layer, mu, var))
    for layer, mu, var in replacements:
        layer.running_mean.copy_(mu)
        layer.running_var.copy_(var)
    return len(sums)


def fit(model, support, mode):
    selected = session.support(support)["unique24"]
    if mode == "moments":
        def activation_pass():
            # One utterance at a time. Padding would disproportionately change
            # statistics for the shortest words.
            for sample in selected:
                few.features(model, [sample])
        layers = collect(model.video.frontend, activation_pass)
        print("Calibrated", layers, "visual BatchNorm layers", flush=True)
    clips = few.features(model, selected)
    fitted = [few.learn(model, clips, selected)]
    if mode == "average":
        for seed in (43, 44):
            permutation = list(selected)
            random.Random(seed).shuffle(permutation)
            fitted.append(few.learn(model, clips, permutation))
    elif mode != "moments":
        raise ValueError("Unknown method")
    update = torch.stack(fitted).mean(dim=0)
    if update.shape != model.video.proj_encoder.weight.shape or not torch.isfinite(update).all():
        raise ValueError("Bad projection")
    return update


def predict(model, checks, update):
    if any("reference" in row or row["role"] != "check" or not row["path"] for row in checks):
        raise ValueError("Expected blinded, completely tracked clips")
    active = sorted(checks, key=lambda r: r["frames"])
    features = few.features(model, active)
    proposals = {r["user"]: update for r in active}
    paths = few.predict(model, features, active, proposals, session.paired.WIDTH)
    answers = {r["id"]: p for r, p in zip(active, paths, strict=True)}
    ordered = [answers[r["id"]] for r in checks]
    session.validate({"proposal": ordered}, checks, keys=("proposal",))
    return ordered


def run(mode):
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    model, _ = short.study.prior_reader()
    selected, blind = session.split(session.read(Path("reserve/index.json"), short.transfer.INDEX))
    start = time.monotonic()
    update = fit(model, selected, mode)
    elapsed = time.monotonic()-start
    print("Support fit", mode, round(elapsed, 3), flush=True)
    support, checks, refs = short.inputs()
    if support != selected:
        raise ValueError("Enrollment changed")
    results = predict(model, checks, update)
    summary = short.summarize(mode, checks, refs, {"unique24": results})
    corpus = predict(model, blind, update)
    return dict(method=mode, prior=session.paired.PUBLIC_PRIOR, index=short.transfer.INDEX,
                support=session.SUPPORT, mass=MIX if mode == "moments" else 0,
                extra=short.EXTRA, scores=summary, predictions=corpus,
                fit_seconds=elapsed, seconds=time.monotonic()-start)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", required=True, action="store_true")
    parser.add_argument("mode", choices=("moments", "average"))
    args = parser.parse_args()
    os.umask(0o077)
    with Path(f"normalize-{args.mode}.json").open("xb") as target:
        target.write(session.encode(run(args.mode)))
    print("Completed", args.mode, flush=True)
