"""Training-only first-convolution experiment on public camera_study enrollment.

For each group from camera_study.partition() and each arm in ARMS:

    packet = temporal_gain.fit(model, support, arm)
    with temporal_gain.restore(model.video, packet) as qv:
        prediction = depth.decode(model, queries, {arm: qv}, arms=(arm,))

Fit all arms before opening queries. Decode separately because depth.decode
caches one frontend per call. No training head, preprocessing or new parameter
survives folding. The identity control still fits projection and attention.
"""
from contextlib import contextmanager
import random

import torch
from torch import nn

if __package__:
    from . import clean_panel as clean
else:
    import clean_panel as clean

depth, few, require = clean.depth, clean.few, clean.require
ARMS = ("identity", "dynamic", "static", "whole")
KERNEL = "frontend.frontend3D.0.weight"
ATTENTION = clean.QV | {depth.PROJECTION}
LIMIT, RATE = .15, .0025


def protocol():
    require(clean.RECIPES["attention"] == ("attention", .00125, False, tuple(range(12)), 16)
            and clean.SEED == depth.SEED == 42 and clean.PASSES == depth.PASSES == 4,
            "Unexpected baseline recipe")
    return dict(version=1, arms=list(ARMS), kernel=KERNEL, gain_parameters=64, gain_limit=LIMIT,
                gain_lr=RATE, gain_transform="tanh", seed=42, passes=4, batch=1, frontend_batch=6,
                projection_rank=16, projection_lr=.00125, attention_rank=4, attention_lr=.00025,
                blocks=list(range(12)), augment=False, clip_lora=1., clip_gain=1.)


def direction(weight, arm):
    """Return a fixed basis per output channel, in PyTorch O,I,T,H,W order."""
    require(arm in ARMS and weight.ndim == 5 and weight.shape[2] == 5, "Wrong arm or kernel")
    base = weight.detach()
    if arm == "identity":
        return torch.zeros_like(base)
    if arm == "whole":
        return base
    static = base.mean(dim=2, keepdim=True)
    return static.expand_as(base) if arm == "static" else base - static


def folded(base, basis, gain):
    return base.detach() + LIMIT * gain.tanh()[:, None, None, None, None] * basis


def _verify(video, packet):
    params = dict(video.named_parameters())
    require(set(packet) == ATTENTION | {KERNEL} and all(
        torch.is_tensor(v) and k in params and not v.requires_grad and v.shape == params[k].shape
        and v.device == params[k].device and v.dtype == params[k].dtype and torch.isfinite(v).all()
        for k, v in packet.items()), "Invalid temporal fit packet")


@contextmanager
def restore(video, packet):
    """Temporarily bind only the new kernel. depth.decode handles the other 25."""
    _verify(video, packet)
    layer = video.frontend.frontend3D[0]
    original = layer.weight
    require(not video.training and not original.requires_grad, "Freeze the reader before replay")
    try:
        layer.weight = nn.Parameter(packet[KERNEL], requires_grad=False)
        yield {k: v for k, v in packet.items() if k != KERNEL}
    finally:
        layer.weight = original


def _support(model, rows):
    """Keep enrollment order, with the exact padded inputs of few.features."""
    n = len(rows)
    require(n in (4, 24) and all(r.get("role") == "fit" and r.get("reference")
                                and r["reference"].strip() and r.get("path") for r in rows)
            and all(len({r[k] for r in rows}) == n for k in ("id", "path", "sha256")),
            "Expected distinct labeled fit rows")
    if n == 24:
        clean.session.support(rows)  # One SoniSpeech speaker, several session IDs.
    else:
        require(len({r["user"] for r in rows}) == 1, "Expected a single phone user")
    groups = []
    hook = model.video.frontend.register_forward_pre_hook(
        lambda _, args: groups.append(args[0].detach()))
    try:
        cache = few.features(model, rows)
    finally:
        hook.remove()
    ordered = sorted(rows, key=lambda r: r["frames"])
    require(len(cache) == n and len(groups) == (n+5)//6, "Unexpected frontend grouping")
    samples = {}
    for i, pixels in enumerate(groups):
        chunk = ordered[i*6:i*6+6]
        require(pixels.shape == (len(chunk), chunk[-1]["frames"], 1, 88, 88),
                "Unexpected normalized support batch")
        for j, row in enumerate(chunk):
            x = cache[row["path"]]
            y = model.labels(row["reference"]).to(x.device)
            require(x.ndim == 2 and len(x) == row["frames"] and not x.requires_grad
                    and torch.isfinite(x).all() and y.ndim == 1 and y.dtype == torch.long
                    and 0 < len(y) <= len(x) - int((y[1:] == y[:-1]).sum()), "Invalid fit alignment")
            samples[row["path"]] = (pixels, j, x, y)
    return [samples[r["path"]] for r in rows]


def _replay(frontend, pixels, kernel):
    # All modules remain in eval mode. No optimizer ever sees a base parameter.
    return torch.func.functional_call(frontend, {KERNEL.removeprefix("frontend."): kernel}, (pixels,))


def fit(model, rows, arm):
    """One selected utterance per AdamW step. Returns absolute, detached weights."""
    cfg = protocol()
    video = model.video
    require(arm in ARMS and torch.is_grad_enabled() and len(video.encoder.encoders) == 12
            and all(not m.training and not m._forward_hooks and not m._forward_pre_hooks
                    for m in video.modules()) and not any(p.requires_grad for p in video.parameters()),
            "Unexpected arm or unfrozen reader with hooks")
    base = video.get_parameter(KERNEL)
    require(base.shape == (64, 1, 5, 7, 7) and base.dtype == torch.float32,
            "Expected stock FP32 temporal kernel")
    samples = _support(model, rows)
    basis = direction(base, arm)
    gain = nn.Parameter(base.new_zeros(64), requires_grad=arm != "identity")
    if gain.requires_grad:
        # Catch changed padding, kernel layout or different CUDA convolution
        # algorithms before comparing adapted readers with the cached control.
        previous = {}
        for pixels, index, cached, _ in samples:
            if id(pixels) not in previous:
                previous[id(pixels)] = _replay(video.frontend, pixels, folded(base, basis, gain)).detach()
            require(torch.equal(previous[id(pixels)][index, :len(cached)], cached),
                    "Zero-gain grouped replay differs from the control")
        del previous

    # Preserve personal_study.fit's initialization order, hooks, per-layer
    # parameter groups and single combined LoRA norm. Clip the new gains
    # separately so their gradients never change the baseline clipping scale.
    from avsr import ProjectionAdapter
    torch.manual_seed(cfg["seed"])
    rng = random.Random(cfg["seed"])
    keys = [depth.PROJECTION] + [f"encoder.encoders.{i}.self_attn.linear_{kind}.weight"
                                 for i in cfg["blocks"] for kind in ("q", "v")]
    adapters, hooks, groups = {}, [], []
    try:
        for key in keys:
            layer = video.get_submodule(key.removesuffix(".weight"))
            projection = key == depth.PROJECTION
            rank = cfg["projection_rank"] if projection else cfg["attention_rank"]
            delta = ProjectionAdapter(layer, rank=rank).to(layer.weight.device)
            hooks.append(layer.register_forward_hook(
                lambda _, args, output, d=delta: output + d(args[0])))
            adapters[key] = (layer, delta)
            rate = cfg["projection_lr"] if projection else cfg["attention_lr"]
            groups.append(dict(params=list(delta.parameters()), lr=rate))
        lora = [p for group in groups for p in group["params"]]
        if gain.requires_grad:
            groups.append(dict(params=[gain], lr=RATE))
        opt = torch.optim.AdamW(groups, fused=base.is_cuda)
        order = list(range(len(samples)))
        for _ in range(cfg["passes"]):
            rng.shuffle(order)
            for i in order:
                pixels, j, x, y = samples[i]
                opt.zero_grad(set_to_none=True)
                if gain.requires_grad:
                    features = _replay(video.frontend, pixels, folded(base, basis, gain))
                    x = features[j, :len(x)].clone()
                    del features
                loss = depth.ft.joint_loss(video, [(x, y)])
                loss.backward()
                nn.utils.clip_grad_norm_(lora, 1., error_if_nonfinite=True)
                if gain.requires_grad:
                    require(gain.grad is not None, "Disconnected temporal gain")
                    nn.utils.clip_grad_norm_([gain], 1., error_if_nonfinite=True)
                opt.step()
        with torch.no_grad():
            packet = {k: layer.weight + d.up.weight @ d.down.weight
                      for k, (layer, d) in adapters.items()}
            packet[KERNEL] = folded(base, basis, gain)
            _verify(video, packet)
            return packet
    finally:
        for handle in hooks:
            handle.remove()
