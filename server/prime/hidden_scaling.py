"""Budget-matched public visual adaptation, from unpadded frontend feature tuples.

fit(model, rows, arm) returns absolute visual weights for speaker_depth.decode.
For a panel retain only fit_compact(...) per person, then materialize(model, p)
or materialize(model, p, donor=next_person_scaled_fit) under the same frozen
base. The latter substitutes only the feed-forward gains. No query features,
decoder weights, additional inference pass or permanent hooks are involved.
"""
from dataclasses import dataclass
import random

import torch
from torch import nn

if __package__:
    from . import finetune as ft
else:
    import finetune as ft

ARMS = ("ordinary", "small", "scaled")
RANK = dict(ordinary=4, small=2, scaled=2)
PROJECTION = "proj_encoder.weight"
QV = tuple(f"encoder.encoders.{i}.self_attn.linear_{name}.weight"
           for i in range(12) for name in ("q", "v"))
FF = tuple(f"encoder.encoders.{i}.{name}.w_2.weight"
           for i in range(12) for name in ("feed_forward", "feed_forward_macaron"))
PASSES, PROJ_RANK = 4, 16
PROJ_RATE, QV_RATE, SCALE_RATE = .00125, .00025, .0025


def protocol(seed=42):
    projection = PROJ_RANK * (512 + 768)
    gains = len(FF) * 3072
    extra = {arm: len(QV) * 2 * 768 * rank + (gains if arm == "scaled" else 0)
             for arm, rank in RANK.items()}
    return dict(version=1, arms=list(ARMS), seed=seed, passes=PASSES, batch=1, fp32=True,
                augment=False, projection_rank=PROJ_RANK, projection_lr=PROJ_RATE,
                projection_parameters=projection, attention_rank=dict(RANK), attention_lr=QV_RATE,
                blocks=list(range(12)), gain="2*sigmoid", gain_parameters=gains, gain_lr=SCALE_RATE,
                extra_parameters=extra, clip_lora=1., clip_gain=1., donor="next_sorted_scales_only")


@dataclass(frozen=True)
class CompactFit:
    arm: str
    lora: dict[str, tuple[torch.Tensor, torch.Tensor]]  # (up, down)
    scales: dict[str, torch.Tensor]  # effective gains, not logits


def _check(condition, reason):
    if not condition:
        raise ValueError(reason)


def _layers(video):
    _check(len(video.encoder.encoders) == 12 and all(
        not m.training and not m._forward_hooks and not m._forward_pre_hooks for m in video.modules())
        and not any(p.requires_grad for p in video.parameters()), "Expected a frozen hook-free reader")
    modules = {k: video.get_submodule(k.removesuffix(".weight")) for k in (PROJECTION, *QV, *FF)}
    projection = modules[PROJECTION]
    width = projection.out_features
    _check(all(isinstance(m, nn.Linear) and m.weight.dtype == torch.float32
               and m.weight.device == projection.weight.device and m.out_features == width
               for m in modules.values()) and all(modules[k].in_features == width for k in QV)
           and all(modules[k].in_features == 4 * width for k in FF),
           "Unexpected FP32 layer shapes or unequal parameter budgets")
    return modules


def _validate(rows, layer):
    _check(len(rows) > 0, "Empty support")
    for x, y, _ in rows:
        _check(x.ndim == 2 and x.shape[1] == layer.in_features and x.dtype == torch.float32
               and not x.requires_grad and x.device == y.device == layer.weight.device
               and y.ndim == 1 and y.dtype == torch.long and 0 < len(y)
               and len(y) + int((y[1:] == y[:-1]).sum()) <= len(x) and torch.isfinite(x).all(),
               "Invalid unpadded support or CTC alignment")


def _scale_input(logits):
    def before(_module, args):
        # w_2 is applied after ReLU and dropout, with dropout disabled.
        return (args[0] * (2 * logits.sigmoid()),)
    return before


def fit_compact(model, rows, arm, *, seed=42):
    """Match personal_study.fit's initialization, optimizer groups, clipping and order."""
    _check(arm in ARMS and torch.is_grad_enabled(), "Unknown arm or disabled gradients")
    video = model.video
    layers = _layers(video)
    _validate(rows, layers[PROJECTION])
    device = layers[PROJECTION].weight.device
    _check(not torch.is_autocast_enabled(device.type), "FP32 fit required")
    from avsr import ProjectionAdapter

    torch.manual_seed(seed)
    rng = random.Random(seed)
    adapters, logits, groups, hooks = {}, {}, [], []
    try:
        for key in (PROJECTION, *QV):
            layer = layers[key]
            rank = PROJ_RANK if key == PROJECTION else RANK[arm]
            delta = ProjectionAdapter(layer, rank=rank).to(device)
            adapters[key] = delta
            hooks.append(layer.register_forward_hook(
                lambda _, args, out, d=delta: out + d(args[0])))
            groups.append(dict(params=list(delta.parameters()),
                               lr=PROJ_RATE if key == PROJECTION else QV_RATE))
        lora = [p for group in groups for p in group["params"]]
        if arm == "scaled":
            for key in FF:
                layer = layers[key]
                a = nn.Parameter(layer.weight.new_zeros(layer.in_features))
                logits[key] = a
                hooks.append(layer.register_forward_pre_hook(_scale_input(a)))
            groups.append(dict(params=list(logits.values()), lr=SCALE_RATE))
        optimizer = torch.optim.AdamW(groups, fused=device.type == "cuda")
        order = list(range(len(rows)))
        for _ in range(PASSES):
            rng.shuffle(order)
            for index in order:
                optimizer.zero_grad(set_to_none=True)
                loss = ft.joint_loss(video, [rows[index][:2]])
                _check(torch.isfinite(loss), "Non-finite support loss")
                loss.backward()
                nn.utils.clip_grad_norm_(lora, 1., error_if_nonfinite=True)
                if logits:
                    _check(all(a.grad is not None for a in logits.values()), "Disconnected hidden units")
                    nn.utils.clip_grad_norm_(list(logits.values()), 1., error_if_nonfinite=True)
                optimizer.step()
        return CompactFit(arm, {k: (d.up.weight.detach(), d.down.weight.detach())
                                for k, d in adapters.items()},
                          {k: 2 * a.detach().sigmoid() for k, a in logits.items()})
    finally:
        for hook in hooks:
            hook.remove()


@torch.no_grad()
def materialize(model, packet, *, donor=None):
    """Fold only columns into W. Linear(x*g,W,b) = Linear(x,W*g[None,:],b)."""
    layers = _layers(model.video)
    _check(packet.arm in ARMS and packet.lora.keys() == {PROJECTION, *QV}
           and packet.scales.keys() == (set(FF) if packet.arm == "scaled" else set()),
           "Incomplete hidden fit")
    if donor is not None:
        _check(packet.arm == donor.arm == "scaled" and donor is not packet and donor.scales.keys() == set(FF),
               "Expected a separate scaled donor")
    scales = packet.scales if donor is None else donor.scales
    result = {}
    for key, (up, down) in packet.lora.items():
        weight = layers[key].weight
        rank = PROJ_RANK if key == PROJECTION else RANK[packet.arm]
        _check(up.shape == (weight.size(0), rank) and down.shape == (rank, weight.size(1))
               and up.device == down.device == weight.device and up.dtype == down.dtype == weight.dtype,
               "Incorrect LoRA factors")
        result[key] = weight + up @ down
    for key, gain in scales.items():
        weight = layers[key].weight
        _check(gain.shape == (weight.size(1),) and gain.device == weight.device
               and gain.dtype == weight.dtype and ((gain > 0) & (gain < 2)).all(), "Invalid hidden gains")
        result[key] = weight * gain[None, :]
    _check(torch.stack([w.isfinite().all() for w in result.values()]).all(), "Non-finite fitted weights")
    return result


def fit(model, rows, arm, *, seed=42):
    return materialize(model, fit_compact(model, rows, arm, seed=seed))
