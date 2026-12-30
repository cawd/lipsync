r"""Public experiment. Does *timing* of ultrasonic supervision help silent video?

On the worker with conversation/, plan.json, echo-targets/, reserve/,
continued-blind/, dev/, base.pth, prior.pt and vendor/auto_avsr:
    python -Bu prime/echo_study.py --public-data-only predict plain --receipt-sha256 HEX
Repeat independently with prior, aligned and rotated. No checkpoint selection.
Only the 300 conversation examples contribute to optimization. The 24 reserve
examples are excluded. No echo, additional head or language model at inference.

Return only echo-{prior,plain,aligned,rotated}.json privately. Local scoring:
    python -B prime/echo_study.py --public-data-only score --receipt-sha256 HEX \
        --reserve /tmp/ls5k/reserve --continued /tmp/ls5k/frontier/conversation-mix/continued \
        --results FOLDER --output echo-scores.json

Primary outcome: all 200 raw word errors, aligned vs plain. Contrast aligned
vs rotated to test timing. The additional 300, short subsets and TaL dev are
regression checks. Reused sessions, one SoniSpeech speaker, no promotion.
"""
import argparse
from copy import deepcopy
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import random
import re
import time
from types import SimpleNamespace

import torch
from torch import nn
from torch.nn import functional as F

if __package__:
    from . import conversation_study as study, echo_targets as echo, lowshot_advance as low
else:
    import conversation_study as study
    import echo_targets as echo
    import lowshot_advance as low

session, few, ft, require = low.session, low.few, low.ft, low.require
paired, public = study.paired, study.public
ARMS = ("prior", "plain", "aligned", "rotated")
PAIRS = (("aligned", "plain"), ("aligned", "rotated"), ("rotated", "plain"),
         ("plain", "prior"), ("aligned", "prior"), ("rotated", "prior"))
SEED, COUNT, PASSES, BATCH = 42, 300, 4, 6
LR, HEAD_LR, FRACTION = 4e-6, .001, .25
STEPS = COUNT * PASSES // BATCH
# Median motion peak per training session, measured before any auxiliary fit.
LAGS = {114: 2, 121: 1, 43: 3, 50: 1, 68: 2, 126: 2, 53: 4, 33: 4, 65: 2,
        136: 2, 35: 3, 79: 1, 12: 1, 124: 2, 86: 2, 18: 2, 37: 2, 97: 2,
        133: 2, 76: 2, 31: 2}


def schedule():
    # Independent order and per-presentation augmentation streams.
    order, draws = random.Random(SEED), random.Random(SEED+1)
    indices = list(range(COUNT))
    for _ in range(PASSES):
        order.shuffle(indices)
        yield [(i, draws.getrandbits(64)) for i in indices]


def protocol(pin, *, prior=False):
    require(re.fullmatch("[0-9a-f]{64}", pin) and (study.BATCH, study.LR, public.BLOCK, echo.DIM)
            == (6, LR, 5, 32) and study.LAYERS == list(range(12)), "Wrong recipe or receipt digest")
    recipe = dict(version=1, arms=list(ARMS), base=paired.BASE, prior=paired.PUBLIC_PRIOR,
                train=echo.DATASET, receipt=pin, clips=COUNT, frames=25104, steps=STEPS,
                seed=SEED, passes=PASSES, batch=BATCH, optimizer="AdamW", lr=LR,
                layers=study.LAYERS, projection=True, bf16=True, augment=True, shift=True,
                schedule_sha256=sha256(session.encode(list(schedule()))).hexdigest(),
                block=public.BLOCK+1, dim=echo.DIM, head_lr=HEAD_LR, fraction=FRACTION,
                loss="joint + scaled smooth_l1", rotate="floor(T/2)", masked_frames=False,
                beam=paired.WIDTH, reserve=low.INDEX, continued=low.INVENTORY, dev=paired.SPLIT)
    if not prior:
        recipe.update(version=2, clock="median_pc1_peak_training_only", lag_slots={str(k):v for k,v in LAGS.items()})
    return recipe


def clock_lags(folder, plan, targets):
    """Match motion peaks from training data alone. Sign is video[t] -> echo[t+lag]."""
    import numpy as np
    _, cues = echo.cohort(folder, plan)
    traces = {}
    shifts = tuple(range(-10,11))
    for cue in cues:
        x = echo.video_activity(folder / (cue["id"]+".gray"), cue)
        y = targets[cue["id"]][:,0]
        scores = echo.correlations(x, y, shifts=shifts)
        traces.setdefault(cue["session"],[]).append(scores)
    scores = {k:np.median(group, axis=0) for k,group in traces.items()}
    offsets = {k:shifts[int(s.argmax())] for k,s in scores.items()}
    require(offsets==LAGS and all(s.max()>.50 for s in scores.values()),
            "Clock alignment changed. Inspect the training source.")
    return {cue["id"]:offsets[cue["session"]] for cue in cues}


def augment(record, seed):
    """Same view and masking draws as ft.augmented_record. Also return the mask."""
    x, y, mirror = record
    rng = random.Random(seed)
    x = mirror if rng.random() < .5 else x
    observed = torch.ones(len(x), dtype=torch.bool, device=x.device)
    limit = min(4, len(x) // 16)
    if limit and rng.random() < .7:
        width = rng.randint(1, limit)
        start = rng.randrange(len(x)-width+1)
        x = x.clone()
        x[start:start+width] = x.mean(0)
        observed[start:start+width] = False
    return (x, y), observed


def regression(states, head, targets, observed, rotated, lags=None):
    """Rotate within each unpadded clip. Give each clip equal weight."""
    require(states.ndim == 3 and len(states) == len(targets) == len(observed) > 0,
            "Mismatched regression batch")
    labels, masks = [], []
    if lags is None:
        lags = [0]*len(targets)
    for target, mask, lag in zip(targets, observed, lags, strict=True):
        n = len(target)
        require(target.shape == (n, echo.DIM) and 0 < n <= states.size(1)
                and mask.shape == (n,) and mask.dtype == torch.bool, "Invalid frame alignment")
        require(0 <= lag < n, "Invalid delay")
        # No wraparound at either boundary. Rotate only the usable span.
        aligned = target[lag:]
        if rotated:
            aligned = aligned.roll(len(aligned)//2, 0)
        labels.append(F.pad(aligned,(0,0,0,lag)))
        masks.append(mask & (torch.arange(n,device=mask.device) < n-lag))
    valid = nn.utils.rnn.pad_sequence(masks, batch_first=True, padding_value=False)
    require(valid.shape == states.shape[:2] and valid.any(1).all(), "Missing observed frames")
    with torch.autocast(states.device.type, enabled=False):
        # Exclude masked and padded rows before the head, even when they are nonfinite.
        x = states.float().masked_fill(~valid.unsqueeze(-1), 0)
        y = nn.utils.rnn.pad_sequence(labels, batch_first=True).detach().masked_fill(~valid.unsqueeze(-1), 0)
        estimate = head(F.layer_norm(x, (x.size(-1),)))
        loss = F.smooth_l1_loss(estimate, y.float(), reduction="none").mean(-1)
        return (loss.masked_fill(~valid, 0).sum(1) / valid.sum(1)).mean()


def calibration(joint, aligned, rotated, projection):
    """One symmetric scale for both arms. No validation, epoch or task tuning."""
    norms = {}
    for name, loss in (("joint", joint), ("aligned", aligned), ("rotated", rotated)):
        gradient, = torch.autograd.grad(loss, projection, retain_graph=True)
        value = float(gradient.float().norm())
        require(math.isfinite(value) and value > 0, "Invalid projection gradient")
        norms[name] = value
    rms = math.hypot(norms["aligned"], norms["rotated"]) / math.sqrt(2)
    # Round once to suppress tiny differences in concurrent GPU reductions.
    weight = float(f'{FRACTION * norms["joint"] / rms:.4g}')
    require(math.isfinite(weight) and weight > 0, "Bad echo coefficient")
    return dict(**norms, weight=weight)


def fit(video, params, records, targets, arm, *, offsets=None):
    require(arm in ARMS[1:] and len(records) == len(targets) == COUNT, "Incomplete training cohort")
    require(not video.training and "proj_encoder.weight" in params, "Wrong reader state")
    torch.manual_seed(SEED)
    layer = video.proj_encoder
    head = nn.Linear(layer.out_features, echo.DIM).to(layer.weight.device)
    optimizer = torch.optim.AdamW([dict(params=list(params.values()), lr=LR),
                                    dict(params=list(head.parameters()), lr=HEAD_LR)],
                                   fused=layer.weight.is_cuda)
    started = time.monotonic()
    scale = None
    steps = 0
    with study.continuation.training_precision():
        for epoch, slots in enumerate(schedule(), 1):
            total = aux = 0.
            for start in range(0, COUNT, BATCH):
                subset = slots[start:start+BATCH]
                batch, observed = zip(*(augment(records[i], seed) for i, seed in subset))
                labels = [targets[i] for i, _ in subset]
                lags = [offsets[i] for i,_ in subset] if offsets is not None else None
                optimizer.zero_grad(set_to_none=True)
                with public.capture(video) as hidden, torch.autocast("cuda", dtype=torch.bfloat16):
                    joint = ft.joint_loss(video, batch)
                middle, = hidden
                if scale is None:
                    # All fits perform the exact same pre-update probe on batch one.
                    aligned = regression(middle, head, labels, observed, False, lags)
                    rotated = regression(middle, head, labels, observed, True, lags)
                    scale = calibration(joint, aligned, rotated, layer.weight)
                    public.log("projection_gradients", arm=arm, **scale)
                    auxiliary = rotated if arm == "rotated" else aligned
                    del aligned, rotated
                elif arm != "plain":
                    auxiliary = regression(middle, head, labels, observed, arm == "rotated", lags)
                loss = joint
                if arm != "plain":
                    loss = joint + scale["weight"] * auxiliary
                    aux += float(auxiliary.detach())
                loss.backward()
                nn.utils.clip_grad_norm_(params.values(), 1., error_if_nonfinite=True)
                if arm != "plain":
                    nn.utils.clip_grad_norm_(head.parameters(), 1., error_if_nonfinite=True)
                optimizer.step()
                total += float(joint.detach())
                steps += 1
            public.log("epoch", arm=arm, epoch=epoch, updates=steps, clips=COUNT,
                       joint=total*BATCH/COUNT, auxiliary=aux*BATCH/COUNT,
                       seconds=round(time.monotonic()-started, 2))
    require(steps == STEPS, "Incomplete training")
    return scale


def train(model, rows, targets, arm):
    if arm == "prior":
        return None
    # Mixed precision can change positional caches. Transfer only trainable
    # parameter tensors to the untouched FP32 inference model after pass four.
    video = deepcopy(model.video)
    params = ft.configure(video, SimpleNamespace(layers=study.LAYERS, train_projection=True))
    records = study.cache(video, rows)
    labels = [torch.from_numpy(targets[path.stem]).to(x.device)
              for (_, path, _, _), (x, _, _) in zip(rows, records, strict=True)]
    require(all(len(x) == len(y) for (x, _, _), y in zip(records, labels, strict=True)),
            "Training view misalignment")
    offsets = clock_lags(Path("conversation"), Path("plan.json"), targets)
    scale = fit(video, params, records, labels, arm,
                offsets=[offsets[path.stem] for _,path,_,_ in rows])
    with torch.no_grad():
        for name, value in params.items():
            require(torch.isfinite(value).all(), "Nonfinite reader parameter")
            model.video.get_parameter(name).copy_(value)
    return scale


@torch.inference_mode()
def decode(model, rows):
    require(all(row["role"] == "check" and "reference" not in row for row in rows),
            "Expected blinded inputs")
    active = sorted((r for r in rows if r["path"]), key=lambda row: row["frames"])
    paths = few.predict(model, few.features(model, active), active, {}, paired.WIDTH)
    by_id = {row["id"]: p for row, p in zip(active, paths, strict=True)}
    ordered = [by_id[row["id"]] if row["path"] else [""] for row in rows]
    session.validate({"video": ordered}, rows, keys=("video",))
    return ordered


@torch.inference_mode()
def tal_dev(model, train_hashes):
    data = session.fusion.cohort(model, "dev")
    hashes = {bytes.fromhex(paired.digest(Path("dev") / (key + ".gray"))) for key in data.ids}
    require(hashes.isdisjoint(train_hashes), "Overlapping TaL clip")
    paths = study.beam.predict(model, data.inputs, paired.WIDTH)
    scores, costs = paired.metrics(data.refs, paths)
    users = sorted(set(data.groups))
    return dict(scores=scores, costs=costs, counts=data.counts, groups=[users.index(g) for g in data.groups])


def predict(arm, pin):
    require(torch.cuda.is_available() and torch.cuda.is_bf16_supported(), "Requires CUDA BF16")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    design = protocol(pin, prior=arm=="prior")
    folder = ft.public_path(Path("conversation"))
    targets = echo.load_targets(Path("echo-targets"), folder, Path("plan.json"), pin)
    model = session.fusion.visual_model()
    rows, digest = ft.dataset(SimpleNamespace(data=folder, limit=None), model)
    require(digest == echo.DATASET and len(rows) == COUNT and
            [r[1].stem for r in rows] == list(targets), "Changed training set or echo order")
    rows.sort(key=lambda r: r[0])
    calibrated = train(model, rows, targets, arm)
    # No query clips have been opened before the final fixed update.
    support, held = low.reserve()
    extra = low.blind_extra(support+held)
    hashes = {r[2] for r in rows}
    require({r["sha256"] for r in held + extra}.isdisjoint(h.hex() for h in hashes),
            "Training/check video overlap")
    result = dict(protocol=design, arm=arm, calibration=calibrated)
    for name, checks in (("predictions", held), ("extra", extra)):
        result[name] = decode(model, checks)
        public.log("decoded", arm=arm, split=name, count=len(checks))
    result["dev"] = tal_dev(model, hashes)
    public.log("tal_dev", arm=arm, **result["dev"]["scores"])
    return result


def comparisons(groups, counts, costs, *, sessions):
    pairs = {}
    for a, b in PAIRS:
        change = paired.compare(groups, counts, costs[b], costs[a])
        if sessions:
            for name in ("improved", "hurt"):
                change["sessions_"+name] = change.pop("speakers_"+name)
        pairs[a+"_vs_"+b] = change
    return pairs


def dev_report(packets):
    data = packets["prior"]["dev"]
    groups, counts = data["groups"], data["counts"]
    require(len(groups) == len(counts) == 97 and len(set(groups)) == 12 and sum(counts) == 761
            and all(type(n) is int and 0 < n < 100 for n in counts), "Wrong TaL cohort")
    scores, costs = {}, {}
    for arm in ARMS:
        row = packets[arm]["dev"]
        scores[arm], costs[arm] = row["scores"], row["costs"]
        require(row["groups"] == groups and row["counts"] == counts and len(costs[arm]) == 97
                and all(type(c) is int and c >= 0 for c in costs[arm])
                and (scores[arm]["clips"], scores[arm]["words"], scores[arm]["errors"], scores[arm]["exact"])
                == (97, 761, sum(costs[arm]), costs[arm].count(0)), "Inconsistent TaL results")
    return dict(scores=scores, comparisons=comparisons(groups, counts, costs, sessions=False))


def later_report(folder, rows, predictions):
    labels = session.read(folder / "manifest.json", low.MANIFEST)[-300:]
    require([r["id"] for r in labels] == [r["id"] for r in rows], "Wrong additional order")
    refs = [r["reference"] for r in labels]
    counts = [len(paired.beam.ev.words(ref)) for ref in refs]
    require(all(5 <= n <= 10 for n in counts), "Wrong additional lengths")

    def summarize(indices):
        labels = [refs[i] for i in indices]
        scores, costs = {}, {}
        for arm in ARMS:
            choices = [predictions[arm][i] for i in indices]
            scores[arm], costs[arm] = paired.metrics(labels, choices)
            scores[arm]["marker_mismatch_clips"] = sum(session.fusion.markers(r) != session.fusion.markers(p[0])
                                                       for r, p in zip(labels, choices, strict=True))
        pairs = comparisons([rows[i]["session"] for i in indices], [counts[i] for i in indices],
                            costs, sessions=True)
        return dict(scores=scores, comparisons=pairs)

    return dict(all=summarize(range(300)), short=summarize([i for i in range(300) if counts[i] <= 8]))


def verify_calibration(packets):
    require(packets["prior"]["calibration"] is None, "Prior was trained")
    probes = {}
    for arm in ARMS[1:]:
        probe = packets[arm]["calibration"]
        require(set(probe) == {"joint", "aligned", "rotated", "weight"} and
                all(math.isfinite(v) and v > 0 for v in probe.values()), "Invalid gradient probe")
        probes[arm] = probe
    require(all(math.isclose(value, probes["plain"][name], rel_tol=.001)
                for probe in probes.values() for name, value in probe.items()), "Unmatched gradient scales")
    return probes


def score(results, root, continued, pin):
    design = protocol(pin)
    _, held = session.split(session.read(root / "index.json", low.INDEX))
    later = low.extra_rows(continued)
    packets, fingerprints = {}, {}
    for arm in ARMS:
        path = results / ("echo-" + arm + ".json")
        require(path.is_file() and not path.is_symlink(), "Missing result")
        data = path.read_bytes()
        row = json.loads(data)
        expected = protocol(pin, prior=True) if arm=="prior" else design
        require(row["arm"] == arm and row["protocol"] == expected, "Unmatched prediction provenance")
        packets[arm], fingerprints[arm] = row, sha256(data).hexdigest()
    calibration_data = verify_calibration(packets)
    dev = dev_report(packets)
    predictions = {arm: row["predictions"] for arm, row in packets.items()}
    additional = {arm: row["extra"] for arm, row in packets.items()}
    session.validate(predictions, held, keys=ARMS)
    session.validate(additional, later, keys=ARMS)
    # Only complete, provenance-checked comparisons reach local references.
    refs, short = session.reference_sets(root, held)

    def summarize(indices):
        return session.summarize(held, refs, predictions, indices, keys=ARMS, contrasts=PAIRS)

    primary = summarize(range(200))
    extra = later_report(continued, later, additional)
    reproduced = {}
    for name, split, expected in (("all", primary, (2006, 2)), ("extra", extra["all"], (1942, 3)),
                                  ("dev", dev, (435, 5))):
        baseline = split["scores"]["prior"]
        reproduced[name] = (baseline["errors"], baseline["exact"]) == expected
    return dict(protocol=design, primary="all.aligned_vs_plain", timing_control="all.aligned_vs_rotated",
                selection=False, speaker_count=1, results_sha256=fingerprints, calibration=calibration_data,
                historical_prior_reproduced=reproduced, all=primary, short=summarize(short), extra=extra, dev=dev)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    steps = cli.add_subparsers(dest="step", required=True)
    worker = steps.add_parser("predict")
    worker.add_argument("arm", choices=ARMS)
    worker.add_argument("--receipt-sha256", required=True)
    local = steps.add_parser("score")
    local.add_argument("--receipt-sha256", required=True)
    for name in ("reserve", "continued", "results", "output"):
        local.add_argument("--" + name, type=Path, required=True)
    args = cli.parse_args()
    os.umask(0o077)
    output = Path(f"echo-{args.arm}.json") if args.step == "predict" else args.output
    require(not output.exists() and not output.is_symlink(), "Choose a fresh output")
    result = (predict(args.arm, args.receipt_sha256) if args.step == "predict" else
              score(args.results, args.reserve, args.continued, args.receipt_sha256))
    with ft.atomic_writer(output) as stream:
        stream.write(session.encode(result))
    print("Verified", output.name, paired.digest(output), flush=True)
