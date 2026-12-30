"""Public 24-example visual adaptation. The language model stays frozen.

One change per arm. All 24 support clips pass through the same frozen visual
frontend once. Every arm learns the same rank-16 projection. Compare adding
rank-4 query/value updates across all 12 encoder blocks or updating all
encoder parameters with a much smaller step. No decoder, training text or
inference graph is added to the resulting visual model.

Worker: python -Bu prime/speaker_depth.py --public-data-only predict mixed
Repeat with stock as a separate experiment. Both use the blind packets
created by session_reserve and lowshot_advance. Local scoring requires
--reserve /tmp/ls5k/reserve --continued /tmp/ls5k/frontier/conversation-mix/continued.
Only the aggregate score file can enter the dashboard.
"""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import random
import time

import torch

if __package__:
    from . import lowshot_advance as cohort
else:
    import lowshot_advance as cohort

session, few, ft = cohort.session, cohort.few, cohort.ft
require = session.require
ARMS = ("projection", "attention", "encoder")
BACKBONES = ("stock", "mixed")
PROJECTION = "proj_encoder.weight"
LAYER_LR = .000004
SUPPORT = 24
PASSES = 4
SEED = 42
BASELINE = "bdd6c391ba5fc7cac457093a19d41166a355740a4576055f2e0f641c18cecc1f"


def protocol(base):
    require(base in BACKBONES, "Unknown starting point")
    original = session.protocol(cohort.INDEX)
    require(few.RECIPE == ("quick", .00125, False, (), 16), "Projection recipe changed")
    spec = dict(version=1, backbone=base, base=original["base_sha256"], seed=SEED,
                previous=original["prior_sha256"] if base == "mixed" else None,
                arms=list(ARMS), batch=1, passes=PASSES, support=SUPPORT, steps=SUPPORT*PASSES,
                decoder="frozen", beam=session.fusion.WIDTH, lr=few.RECIPE[1], rank=few.RECIPE[4],
                attention_rank=4, attention_lr=.00025, encoder_lr=LAYER_LR,
                index=cohort.INDEX, continued=cohort.INVENTORY)
    return spec


def samples(model, rows):
    """Match the extraction groups, order and tensors in few.learn."""
    require(len(rows) == SUPPORT, "Wrong number of enrollment examples")
    data = few.features(model, rows)
    result = []
    for r in session.support(rows)["unique24"]:
        values = data[r["path"]]
        labels = model.labels(r["reference"]).to(values.device)
        result.append((values, labels, values))
    return validate(result)


def validate(rows):
    require(len(rows) == SUPPORT, "Wrong number of training examples")
    for x,y,_ in rows:
        require(x.ndim == 2 and y.ndim == 1 and x.device == y.device and y.dtype == torch.long
                and len(y) > 0 and int((y[1:] == y[:-1]).sum()) + len(y) <= len(x)
                and bool(torch.isfinite(x).all()) and not x.requires_grad, "Bad alignment or feature")
    return rows


@contextmanager
def restore(video, proposed):
    """Install only an experimental set of encoder parameters and always undo it."""
    current = dict(video.named_parameters())
    require(all(k.startswith("encoder.") and k in current and v.shape == current[k].shape
                and v.dtype == current[k].dtype and v.device == current[k].device
                and bool(torch.isfinite(v).all()) for k,v in proposed.items()), "Invalid encoder override")
    original = {k:current[k].detach().clone() for k in proposed}
    try:
        with torch.no_grad():
            for k,v in proposed.items():
                current[k].copy_(v)
        yield
    finally:
        with torch.no_grad():
            for k,v in original.items():
                current[k].copy_(v)


def full_encoder(video, rows, adapter, objective):
    """Joint projection and backbone update. No mutable statistics or activation dropout."""
    validate(rows)
    require(not video.training and not any(p.requires_grad for p in video.parameters()),
            "Expected a frozen visual reader")
    params = {k:v for k,v in video.named_parameters() if k.startswith("encoder.")}
    require(params and not video.proj_encoder._forward_hooks, "No encoder or dirty projection")
    torch.manual_seed(SEED)
    layer = video.proj_encoder
    delta = adapter(layer, rank=few.RECIPE[-1]).to(layer.weight.device)
    group = list(delta.parameters())
    body = list(params.values())
    # Preserve every original parameter even on cancellation or a failed fit.
    with restore(video, params):
        hook = layer.register_forward_hook(lambda _layer, args, out: out + delta(args[0]))
        try:
            for p in body:
                p.requires_grad_(True)
            opt = torch.optim.AdamW([dict(params=group, lr=few.RECIPE[1]), dict(params=body, lr=LAYER_LR)],
                                    fused=layer.weight.is_cuda)
            rng, order = random.Random(SEED), list(range(len(rows)))
            for epoch in range(PASSES):
                rng.shuffle(order)
                total = 0.
                for i in order:
                    opt.zero_grad(set_to_none=True)
                    loss = objective(video, [rows[i][:2]])
                    loss.backward()
                    for g in (group,body):
                        torch.nn.utils.clip_grad_norm_(g, 1., error_if_nonfinite=True)
                    opt.step()
                    total += loss.detach().item()
                print(json.dumps(dict(arm="encoder", epoch=epoch+1, loss=total/len(rows))), flush=True)
            with torch.no_grad():
                state = {k:v.detach().clone() for k,v in params.items()}
                state[PROJECTION] = layer.weight + delta.up.weight @ delta.down.weight
                return state
        finally:
            hook.remove()
            for p in body:
                p.requires_grad_(False)
                p.grad = None


def fit(model, rows, arm):
    require(arm in ARMS, "Unexpected arm")
    validate(rows)
    import personal_study
    from avsr import ProjectionAdapter
    video = model.video
    require(not video.training and not any(p.requires_grad for p in video.parameters())
            and len(video.encoder.encoders) == 12, "Unfrozen or incompatible encoder")
    if arm == "encoder":
        changes = full_encoder(video, rows, ProjectionAdapter, ft.joint_loss)
    else:
        recipe = few.RECIPE
        if arm == "attention":
            recipe = ("attention", recipe[1], False, tuple(range(12)), recipe[-1])
        changes = personal_study.fit(model, rows, range(SUPPORT), recipe)
        require(len(changes) == (25 if arm == "attention" else 1), "Incorrect attention layers")
    require(PROJECTION in changes and not any(p.requires_grad for p in video.parameters())
            and not any(m._forward_hooks for m in video.modules()), "Training state leaked")
    return {k:v.detach() for k,v in changes.items()}


@torch.inference_mode()
def decode(model, held, weights, *, arms=ARMS):
    require(set(weights) == set(arms) and len(held) == len({r["id"] for r in held}) > 0
            and all(r["role"] == "check" and "reference" not in r for r in held), "Expected blind checks")
    active = sorted((r for r in held if r["path"]), key=lambda r: r["frames"])
    features = few.features(model, active)
    outputs = {}
    for name in arms:
        packet = weights[name]
        projection = packet[PROJECTION]
        require(torch.isfinite(projection).all() and projection.shape == model.video.proj_encoder.weight.shape,
                "Unexpected projection")
        start = time.monotonic()
        with restore(model.video, {k:v for k,v in packet.items() if k != PROJECTION}):
            update = {r["user"]:projection for r in active}
            paths = few.predict(model, features, active, update, session.fusion.WIDTH)
        by_id = {r["id"]: p for r,p in zip(active, paths, strict=True)}
        outputs[name] = [by_id[r["id"]] if r["path"] else [""] for r in held]
        print(json.dumps(dict(arm=name, clips=len(held), seconds=round(time.monotonic()-start,3))), flush=True)
    session.validate(outputs, held, keys=arms)
    return outputs


def suite(model, training, groups):
    initial = model.video.proj_encoder.weight.detach().clone()
    proposals = {}
    for arm in ARMS:
        start = time.monotonic()
        proposals[arm] = fit(model, training, arm)
        require(torch.equal(model.video.proj_encoder.weight, initial), "Projection changed during training")
        print(arm, "fit seconds", round(time.monotonic()-start, 3), flush=True)
    return {name:decode(model, held, proposals) for name,held in groups.items()}


def predict(base):
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    require(torch.cuda.is_available(), "Use the remote public CUDA workspace")
    spec = protocol(base)
    rows, held = cohort.reserve()
    extra = cohort.blind_extra(rows + held)
    # visual_model verifies every base, source and vocabulary hash. Reload
    # the immutable stock weights before fitting the stock experiment.
    model = session.fusion.visual_model()
    if base == "stock":
        model.video.load_state_dict(torch.load("base.pth", map_location="cpu", weights_only=True))
        model.video.requires_grad_(False).eval()
    return dict(protocol=spec, **suite(model, samples(model, rows), dict(predictions=held, extra=extra)))


def panel(rows, refs, outputs, selected, *, arms=ARMS):
    groups = [rows[i]["session"] for i in selected]
    labels = [refs[i] for i in selected]
    counts = [len(session.fusion.beam.ev.words(r)) for r in labels]
    scores, losses, changes = {}, {}, {}
    for arm in arms:
        scores[arm], losses[arm] = session.paired.metrics(labels, [outputs[arm][i] for i in selected])
    for arm in arms[1:]:
        a, b = losses[arms[0]], losses[arm]
        effect = session.paired.compare(groups, counts, a, b)
        for metric in ("improved","hurt"):
            effect["sessions_"+metric] = effect.pop("speakers_"+metric)
        effect.update(exact_lost=sum(u == 0 < v for u,v in zip(a,b)),
                      exact_gained=sum(v == 0 < u for u,v in zip(a,b)))
        changes[arm+"_vs_"+arms[0]] = effect
    return dict(scores=scores, comparisons=changes, clips=len(labels), words=sum(counts),
                sessions=len(set(groups)))


def score(base, root, continued, output, control):
    support, held = session.split(session.read(root/"index.json", cohort.INDEX))
    later = cohort.extra_rows(continued)
    data = output.read_bytes()
    packet = json.loads(data)
    require(set(packet) == {"protocol", "predictions", "extra"} and packet["protocol"] == protocol(base),
            "Prediction protocol changed")
    for items, key in ((held, "predictions"), (later, "extra")):
        session.validate(packet[key], items, keys=ARMS)
    if base == "mixed":
        require(control and session.paired.digest(control) == BASELINE, "Missing frozen control")
        require(json.loads(control.read_bytes())["predictions"]["unique24_raw"] == packet["predictions"]["projection"],
                "Historical projection did not reproduce, do not compare")
    refs, short = session.reference_sets(root, held)
    extra = session.read(continued/"manifest.json", cohort.MANIFEST)[-300:]
    require([r["id"] for r in extra] == [r["id"] for r in later], "Wrong extra cohort order")
    labels = [r["reference"] for r in extra]
    n = [len(session.fusion.beam.ev.words(r)) for r in labels]
    require(len(held) == 200 and len(later) == 300 and all(5 <= count <= 10 for count in n),
            "Incomplete evaluation")
    return dict(protocol=protocol(base), selection=False, primary="all.attention_vs_projection",
                predictions_sha256=hashlib.sha256(data).hexdigest(), checked_historical=(base=="mixed"),
                all=panel(held,refs,packet["predictions"],range(200)),
                short=panel(held,refs,packet["predictions"],short),
                extra=panel(later,labels,packet["extra"],range(300)),
                extra_short=panel(later,labels,packet["extra"],[i for i,v in enumerate(n) if v <= 8]))


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    modes = cli.add_subparsers(dest="mode", required=True)
    gpu = modes.add_parser("predict")
    gpu.add_argument("base", choices=BACKBONES)
    local = modes.add_parser("score")
    local.add_argument("base", choices=BACKBONES)
    for name in ("reserve", "continued", "predictions", "output"):
        local.add_argument("--"+name, type=Path, required=True)
    local.add_argument("--control", type=Path)
    args = cli.parse_args()
    if args.mode == "predict":
        path = Path("depth-"+args.base+".json")
        value = predict(args.base)
    else:
        path = args.output
        value = score(args.base,args.reserve,args.continued,args.predictions,args.control)
    encoded = session.encode(value)
    with path.open("xb") as handle:
        handle.write(encoded)
    print(args.mode, "verified", hashlib.sha256(encoded).hexdigest(), flush=True)
