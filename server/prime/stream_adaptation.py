"""Does the next verified message help a silent reader?

This file is a public research driver. Use SoniSpeech training cues in
recording order, no automatic labels. Leave the 200 and 300 query answers on
the local scorer. Nothing here opens personal examples or installs a model.

Each incremental arm starts with exactly the existing 24 x 4 fit. Later
messages cost four gradient steps each. Keep Adam moments across messages.
Only 'fresh' and 'replay' use the new labels. The 'repeat' control replays
the first 24 labels at the same step budget. 'refit' reorders all available
history from scratch with the ordinary offline recipe.
"""
import argparse
from contextlib import contextmanager
import hashlib
import math
import os
from pathlib import Path
import random
from time import monotonic

import torch

if __package__:
    from . import reader_average as study
else:
    import reader_average as study

depth, clean, session, require = study.depth, study.clean, study.session, study.require
INITIAL = 24
SEED = 42
MILESTONES = (24, 48, 96, 192, 384, 768, 1248)
STREAM = ("repeat", "fresh", "replay")
ARMS = (*STREAM, "refit")
BASES = ("stock", "clean")
PHASES = {"early": (24, 48, 96, 192), "late": (384, 768, 1248)}
CORPUS = "13da927d619d8eceeb23c8676bb18072e66afca01278346e977963e4146de479"
DOMAINS = ("later", "reserve")
PROJECTION = "proj_encoder.weight"


def updates(arm, n):
    """An independent stream per block, defined even when the final size is unknown."""
    require(arm in ARMS and n in MILESTONES, "Unregistered arm or exposure")
    rng = random.Random(SEED)
    order = list(range(n if arm == "refit" else INITIAL))
    for _ in range(4):
        rng.shuffle(order)
        yield from order
    if arm == "refit":
        return
    for i in range(INITIAL, n):
        if arm == "repeat":
            if (i - INITIAL) % 6 == 0:
                rng.shuffle(order)
            start = (i - INITIAL) % 6 * 4
            yield from order[start:start+4]
        elif arm == "fresh":
            yield from (i, i, i, i)
        else:
            # Uniform history without replacement. End on the current example.
            a, b = rng.sample(range(i), 2)
            yield from (a, i, b, i)


def protocol(base, arm, n):
    schedule = list(updates(arm, n))
    require(base in BASES and session.fusion.WIDTH == 6 and len(schedule) == 4*n,
            "Changed beam or support")
    return dict(version=1, base=base, base_sha256=session.paired.BASE,
                prior_sha256=study.CHECKPOINT if base == "clean" else None,
                training_sha256=CORPUS, source="SoniSpeech_silent_train",
                reserve=depth.cohort.INDEX, later=depth.cohort.INVENTORY,
                order_sha256=hashlib.sha256(session.encode(schedule)).hexdigest(),
                arm=arm, seen=len(set(schedule)), exposure=n, steps=len(schedule),
                seed=SEED, projection_rank=16, projection_lr=.00125, qv_rank=4,
                qv_lr=.00025, batch=1, optimizer="AdamW", beam=6, decoder="frozen")


def query_key(rows):
    return hashlib.sha256(session.encode([(r["id"],r["sha256"]) for r in rows])).hexdigest()


def rollout(train, arm, milestones):
    """Construct and train only on the newly available prefix at each checkpoint."""
    previous = 0
    for n in milestones:
        start = monotonic()
        order = list(updates(arm, n))
        if previous:
            require(arm != "refit" and order[:4*previous] == list(updates(arm, previous)),
                    "Earlier updates changed")
        losses = [train(i) for i in order[4*previous:]]
        seconds = monotonic() - start
        require(n > previous and len(losses) == 4*(n-previous) and
                all(math.isfinite(x) and x >= 0 for x in losses), "Bad optimization")
        previous = n
        yield n, dict(steps=len(losses), seconds=round(seconds, 4),
                      loss=sum(losses)/len(losses))


@contextmanager
def learner(video, rows, adapter, objective):
    """Same initialization, optimizer, clipping and frozen reader as personal_study.fit."""
    require(not video.training and not any(p.requires_grad for p in video.parameters())
            and not any(m._forward_hooks for m in video.modules()), "Training state already active")
    keys = ["proj_encoder"] + [f"encoder.encoders.{i}.self_attn.linear_{suffix}"
                              for i in range(12) for suffix in ("q", "v")]
    torch.manual_seed(SEED)
    hooks, groups, layers = [], [], {}
    try:
        for name in keys:
            layer = video.get_submodule(name)
            projection = name == "proj_encoder"
            delta = adapter(layer, rank=16 if projection else 4).to(layer.weight.device)
            hooks.append(layer.register_forward_hook(
                lambda _, args, out, d=delta: out+d(args[0])))
            layers[name+".weight"] = (layer, delta)
            groups.append(dict(params=list(delta.parameters()), lr=.00125 if projection else .00025))
        optimizer = torch.optim.AdamW(groups, fused=video.proj_encoder.weight.is_cuda)
        parameters = [p for group in groups for p in group["params"]]

        def train(i):
            optimizer.zero_grad(set_to_none=True)
            loss = objective(video, [rows[i][:2]])
            loss.backward()
            torch.nn.utils.clip_grad_norm_(parameters, 1., error_if_nonfinite=True)
            optimizer.step()
            return float(loss.detach())

        @torch.no_grad()
        def snapshot():
            values = {k: layer.weight + d.up.weight @ d.down.weight for k, (layer, d) in layers.items()}
            require(set(values) == clean.QV | {PROJECTION}
                    and all(torch.isfinite(p).all() for p in values.values()), "Invalid update")
            return values
        yield train, snapshot
    finally:
        for h in hooks:
            h.remove()


def load_inputs(limit):
    if __package__:
        from . import chronological_dose as dose
    else:
        import chronological_dose as dose
    rows = dose.select(dose.load(), limit, arm="chronological")
    support, reserve = depth.cohort.reserve()
    later = depth.cohort.blind_extra(support+reserve)
    checks = reserve+later
    all_rows = rows+support+checks
    require(len(rows) == limit and (len(later), len(reserve)) == (300, 200)
            and all(r["role"] == "fit" and r["reference"] for r in rows)
            and all(r["role"] == "check" and "reference" not in r for r in checks)
            and len({r["sha256"] for r in all_rows}) == len(all_rows)
            and {r["session"] for r in rows}.isdisjoint(r["session"] for r in later),
            "Enrollment/held data separation failed")
    return rows, dict(later=later, reserve=reserve)


def features(model, source):
    # Match the original feature padding groups for 24, independent of future arrivals.
    rows = []
    for offset in range(0, len(source), INITIAL):
        chunk = source[offset:offset+INITIAL]
        data = depth.few.features(model, chunk)
        block = [(data[r["path"]], model.labels(r["reference"]).cuda(), data[r["path"]])
                 for r in chunk]
        rows.extend(depth.validate(block))
    return rows


def schedule_fit(model, source, arm, checkpoints):
    from avsr import ProjectionAdapter
    require(tuple(sorted(set(checkpoints))) == tuple(checkpoints) and checkpoints
            and set(checkpoints) <= set(MILESTONES), "Wrong evaluation plan")
    count = INITIAL if arm == "repeat" else max(checkpoints)
    started = monotonic()
    data = features(model, source[:count])
    prepared = round(monotonic()-started, 4)
    print("examples", len(data), "frontend", prepared, flush=True)
    weights, traces = {}, {}
    for group in ([[n] for n in checkpoints] if arm == "refit" else [checkpoints]):
        with learner(model.video, data, ProjectionAdapter, depth.ft.joint_loss) as (train, snapshot):
            for n, trace in rollout(train, arm, group):
                weights[str(n)] = snapshot()
                traces[str(n)] = trace
                print("fit", arm, n, trace, flush=True)
    require(not any(m._forward_hooks for m in model.video.modules()), "Leaked hook")
    return weights, traces, prepared


def predict(base, arm, phase):
    require(torch.cuda.is_available(), "Use public CUDA worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    checkpoints = PHASES[phase]
    if arm == "repeat":
        require(phase == "early", "No repeated control beyond 192")
        checkpoints = (192,)
    if arm == "refit":
        require(phase == "early", "Offline comparison only at 192")
        checkpoints = (192,)
    source, held = load_inputs(max(checkpoints))
    model = study.reader(base)
    weights, traces, prepared = schedule_fit(model, source, arm, checkpoints)
    # Start of the ordinary streaming fit must match a fresh, standard 24-clip fit.
    if phase == "early" and arm == "replay":
        same = depth.fit(model, features(model, source[:INITIAL]), "attention")
        require(all(torch.equal(same[k], v) for k, v in weights["24"].items()),
                "Did not reproduce the ordinary enrollment")
        print("exact enrollment replay", len(same), flush=True)
    for domain in DOMAINS:
        start = monotonic()
        predictions = depth.decode(model, held[domain], weights, arms=tuple(weights))
        elapsed = round(monotonic()-start, 4)
        yield domain, dict(domain=domain, device=torch.cuda.get_device_name(), query_key=query_key(held[domain]),
                           design=[protocol(base, arm, n) for n in checkpoints],
                           trace=traces, frontend_seconds=prepared, decode_seconds=elapsed,
                           predictions=predictions)


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.add_argument("--base", choices=BASES, required=True)
    cli.add_argument("--arm", choices=ARMS, required=True)
    cli.add_argument("--phase", choices=tuple(PHASES), default="early")
    args = cli.parse_args()
    prefix = f"stream-{args.base}-{args.arm}-{args.phase}"
    for domain, result in predict(args.base, args.arm, args.phase):
        path = Path(f"{prefix}-{domain}.json")
        raw = session.encode(result)
        with path.open("xb") as f:
            f.write(raw)
        print("verified", path.name, hashlib.sha256(raw).hexdigest(), flush=True)
