r"""Blind four-shot TaL80 comparison from stock and the independently trained prior.

Use a fresh CUDA workspace with the public day_transfer dependencies,
clean_prior.py, clean-fit/epoch-004.pt and only the selected panel.
  python -Bu prime/clean_panel.py --public-data-only predict --split dev \
    --checkpoint-sha256 "$CHECKPOINT_SHA" --dataset-sha256 "$CLEAN_SHA" \
    --output panel-dev-predictions.json

Return only the predictions for local scoring on the machine with sealed/.
  python -B prime/clean_panel.py --public-data-only score --split dev \
    --checkpoint-sha256 "$CHECKPOINT_SHA" --dataset-sha256 "$CLEAN_SHA" \
    --predictions panel-dev-predictions.json --output panel-dev-scores.json

Replace dev with test only after freezing the protocol. No query transcript
is staged for prediction. All four-shot updates are temporary and per person.
"""
import argparse
from hashlib import file_digest, sha256
from itertools import product
import json
import math
import os
from pathlib import Path
import re

import torch

if __package__:
    from . import clean_prior as prior, day_transfer as day
    from .export_tuned import TRAINABLE, apply_updates
else:
    import clean_prior as prior
    import day_transfer as day
    from export_tuned import TRAINABLE, apply_updates

depth, few, session = day.depth, day.few, day.session
paired, require = session.paired, session.require
CHECKPOINT = Path("clean-fit/epoch-004.pt")
FIRST_DATASET = "e6868c4b927d667a594f79ac0fabe53fec7c77d7b499b9a49652f1b457dbc833"
BACKBONES = ("stock", "clean")
ARMS = ("zero", "projection", "other_projection", "attention", "other_attention")
CONTRASTS = (("attention", "projection"), ("projection", "zero"), ("attention", "zero"),
             ("projection", "other_projection"), ("attention", "other_attention"),
             ("other_projection", "zero"), ("other_attention", "zero"),
             ("other_attention", "other_projection"))
COUNTS = {"dev": (10, 39, 294, 31, 222), "test": (9, 41, 335, 28, 208)}
PASSES, SHOTS, SEED = 4, 4, 42
RECIPES = {"projection": ("quick", .00125, False, (), 16),
           "attention": ("attention", .00125, False, tuple(range(12)), 16)}
QV = {f"encoder.encoders.{i}.self_attn.linear_{kind}.weight"
      for i in range(12) for kind in ("q", "v")}


def prior_spec(checkpoint_sha256, dataset_sha256, *, balanced=False):
    """Public provenance for a full four-pass training packet, shared with the 24-shot study."""
    require(all(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value)
                for value in (checkpoint_sha256, dataset_sha256))
            and checkpoint_sha256 not in (dataset_sha256, prior.BASE, paired.PUBLIC_PRIOR)
            and dataset_sha256 not in (prior.HISTORICAL, prior.TRAIN, prior.FRESH, FIRST_DATASET)
            and prior.BASE == paired.BASE and prior.TOTAL == 8320 and prior.quota_for("all") == 2080,
            "Expected independent clean checkpoint and dataset digests")
    result = dict(checkpoint_sha256=checkpoint_sha256, plan_sha256=prior.PLAN,
                dataset_sha256=dataset_sha256, base_sha256=prior.BASE,
                version=1, complete=True, epoch=4, clips=8775, processed=2535,
                auxiliary_clips=8320, aux_per_epoch=2080, layers=list(range(12)),
                train_projection=True, batch_size=6, bf16=True, shift=True, augment=True,
                seed=42, lr=.000013, word_risk=0., initial_sha256=None, initial_dataset_sha256=None)
    if balanced:
        result.update(balance_sources=True)
    return result


def validate_packet(packet, spec):
    expected = {k: v for k, v in spec.items() if k not in ("checkpoint_sha256", "plan_sha256")}
    require(isinstance(packet, dict) and set(packet) == set(expected) | {"loss", "weights"}
            and prior.encode({k: packet[k] for k in expected}) == prior.encode(expected)
            and isinstance(packet["loss"], float) and 0 <= packet["loss"] < math.inf
            and isinstance(packet["weights"], dict) and packet["weights"],
            "Wrong checkpoint recipe, cohort or pass")
    return packet["weights"]


def install_clean(video, weights):
    """Only the precise set trained by finetune.configure(all + projection)."""
    params = {k: p for k, p in video.named_parameters() if k.startswith(TRAINABLE)}
    require(not video.training and not any(p.requires_grad for p in video.parameters())
            and len(video.encoder.encoders) == 12 and QV <= params.keys()
            and depth.PROJECTION in params and params.keys() == weights.keys()
            and all(type(v) is torch.Tensor and v.dtype == torch.float32 and not v.requires_grad
                    for v in weights.values()), "Incomplete or unfrozen clean visual encoder")
    # The shared implementation checks every shape, finite value and name before the first copy.
    apply_updates(video, weights)


def load_clean(checkpoint_sha256, dataset_sha256, checkpoint=CHECKPOINT, *, balanced=False):
    """Load the pinned stock reader and apply only the new full TaL80 prior."""
    spec = prior_spec(checkpoint_sha256, dataset_sha256, balanced=balanced)
    path = Path(checkpoint)
    require(path.is_file() and not path.is_symlink()
            and depth.ft.public_path(path) == path.absolute(), "Missing or linked clean checkpoint")
    with path.open("rb") as stream:
        require(file_digest(stream, "sha256").hexdigest() == checkpoint_sha256,
                "Wrong clean checkpoint digest")
        stream.seek(0)
        weights = validate_packet(torch.load(stream, map_location="cpu", weights_only=True), spec)
    model = day.stock()
    install_clean(model.video, weights)
    return model


def protocol(split, checkpoint_sha256, dataset_sha256, *, balanced=False):
    require(split in COUNTS and few.RECIPE == RECIPES["projection"] and session.fusion.WIDTH == 6,
            "Unexpected four-shot protocol")
    people, clips, words, short, short_words = COUNTS[split]
    return dict(version=1, split=split, index_sha256=prior.PANELS[split], people=people,
                clean=prior_spec(checkpoint_sha256, dataset_sha256, balanced=balanced), backbones=list(BACKBONES),
                arms=list(ARMS), donor="next_sorted_person", clips=clips, words=words,
                short=short, short_words=short_words, exact="first_choice", decoder="raw",
                shots=SHOTS, passes=PASSES, updates=PASSES*SHOTS, seed=SEED, batch_size=1,
                beam=6, projection_rank=16, projection_lr=.00125, attention_rank=4,
                attention_lr=.00025, blocks=list(range(12)), augment=False)


def people(support, held):
    """Return disjoint support groups and a fixed cyclic donor with no self assignments."""
    rows = support + held
    require(held and all(r.get("role") == "check" and "reference" not in r for r in held)
            and all(r.get("role") == "fit" and r.get("reference") for r in support)
            and len(prior.phrases(support)) == len(support)
            and len({r["cohort"] for r in rows}) == 1
            and all(r["cohort"] in COUNTS for r in rows)
            and len({r["id"] for r in rows}) == len({r["sha256"] for r in rows})
            == len({r["path"] for r in rows}) == len(rows), "Expected distinct blinded panel rows")
    users = sorted({r["user"] for r in support})
    groups = {u: [r for r in support if r["user"] == u] for u in users}
    require(len(users) >= 2 and set(users) == {r["user"] for r in held}
            and all(len(q) == SHOTS for q in groups.values()), "Expected four clips and later checks per person")
    return groups, dict(zip(users, users[1:] + users[:1], strict=True))


def fit_one(model, rows, *, attention_only=False):
    require(len(rows) == SHOTS and len({r["user"] for r in rows}) == 1
            and all(r.get("role") == "fit" and r.get("reference") for r in rows),
            "Fit requires one person's enrollment only")
    from personal_study import fit
    video = model.video
    require(not video.training and not any(p.requires_grad for p in video.parameters())
            and not any(m._forward_hooks for m in video.modules()), "Unfrozen reader or residual hooks")
    # No query or other person's image can affect padding or cached features.
    features = few.features(model, rows)
    training = []
    for row in rows:
        x = features[row["path"]]
        y = model.labels(row["reference"]).to(x.device)
        require(x.ndim == 2 and len(x) == row["frames"] and not x.requires_grad
                and torch.isfinite(x).all() and y.ndim == 1 and y.dtype == torch.long
                and 0 < len(y) <= len(x) - int((y[1:] == y[:-1]).sum()), "Invalid enrollment alignment")
        training.append((x, y, x))
    params = dict(video.named_parameters())
    original = {key: params[key].detach().clone() for key in QV | {depth.PROJECTION}}
    fits = {}
    for name, recipe in RECIPES.items():
        if attention_only and name != "attention":
            continue
        packet = fit(model, training, range(SHOTS), recipe, seed=SEED, epochs=PASSES)
        keys = {depth.PROJECTION} | (QV if name == "attention" else set())
        require(packet.keys() == keys and all(
            v.shape == params[k].shape and v.dtype == params[k].dtype and v.device == params[k].device
            and not v.requires_grad and torch.isfinite(v).all() for k, v in packet.items()),
            "Invalid fitted projection or query/value updates")
        require(all(torch.equal(params[k], v) for k, v in original.items())
                and not any(m._forward_hooks for m in video.modules())
                and not any(p.requires_grad for p in video.parameters()), "Adaptation leaked into the base")
        fits[name] = packet
    return fits


@torch.inference_mode()
def decode(model, held, fits, donors, *, arms=ARMS):
    """One person at a time. Every arm uses the same padded feature batch."""
    require(set(fits) == set(donors) == set(donors.values()) == {r["user"] for r in held}
            and all(u != v for u, v in donors.items())
            and all(r["role"] == "check" and "reference" not in r for r in held),
            "Incorrect donors or unblinded checks")
    result = {}
    for user, donor in donors.items():
        rows = sorted((r for r in held if r["user"] == user), key=lambda r: (r["frames"], r["id"]))
        features = few.features(model, rows)
        for r in rows:
            result[r["id"]] = dict(id=r["id"])
        for name in arms:
            key = donor if name.startswith("other_") else user
            update = {} if name == "zero" else fits[key][name.removeprefix("other_")]
            projection = {user: update[depth.PROJECTION]} if update else {}
            with depth.restore(model.video, {k:v for k, v in update.items() if k != depth.PROJECTION}):
                paths = few.predict(model, features, rows, projection, session.fusion.WIDTH)
            for row, choices in zip(rows, paths, strict=True):
                result[row["id"]][name] = choices
    return [result[r["id"]] for r in held]


def unpack(values, held, *, keys=ARMS):
    require(isinstance(values, list) and len(values) == len(held)
            and all(isinstance(item, dict) and set(item) == {"id", *keys} and item["id"] == r["id"]
                    for item, r in zip(values, held, strict=True)), "Missing or misordered panel output")
    arms = {name: [item[name] for item in values] for name in keys}
    session.validate(arms, held, keys=keys)
    return arms


def predict(split, checkpoint_sha256, dataset_sha256, checkpoint=CHECKPOINT, *, balanced=False):
    design = protocol(split, checkpoint_sha256, dataset_sha256, balanced=balanced)
    require(torch.cuda.is_available(), "Use the public CUDA worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    support, held = prior.panel(Path.cwd(), split)
    groups, donors = people(support, held)
    require(len(groups) == design["people"] and len(held) == design["clips"], "Incorrect panel size")
    # Freeze all fits for both readers before extracting any query features.
    models = dict(stock=day.stock(), clean=load_clean(checkpoint_sha256, dataset_sha256, checkpoint, balanced=balanced))
    proposals = {base: {u: fit_one(model, rows) for u, rows in groups.items()} for base, model in models.items()}
    packets = {}
    for base, model in models.items():
        packets[base] = decode(model, held, proposals[base], donors)
        unpack(packets[base], held)
    return dict(protocol=design, predictions=packets)


def compare(groups, counts, after, before):
    """Word-weighted errors with speaker-level pairing and all 2**N sign flips."""
    speakers = sorted(set(groups))
    require(2 <= len(speakers) <= 10, "Expected a small multi-person panel")
    effect = paired.compare(groups, counts, before, after)
    delta = [sum(a - b for g, a, b in zip(groups, after, before, strict=True) if g == user)
             for user in speakers]
    flips = [sum(sign * d for sign, d in zip(signs, delta, strict=True))
             for signs in product((-1, 1), repeat=len(speakers))]
    effect.update(exact_sign_flip_p=sum(abs(x) >= abs(sum(delta)) for x in flips) / len(flips),
                  speakers_tied=delta.count(0),
                  exact_gained=sum(a == 0 < b for a, b in zip(after, before, strict=True)),
                  exact_lost=sum(b == 0 < a for a, b in zip(after, before, strict=True)))
    return effect


def summary(held, references, predictions, indices):
    groups = [held[i]["user"] for i in indices]
    refs = [references[i] for i in indices]
    counts = [len(few.beam.ev.words(text)) for text in refs]
    results, errors = {}, {}
    for base in BACKBONES:
        metrics, costs = {}, {}
        for arm in ARMS:
            metrics[arm], costs[arm] = paired.metrics(refs, [predictions[base][arm][i] for i in indices])
        changes = {f"{a}_vs_{b}": compare(groups, counts, costs[a], costs[b]) for a, b in CONTRASTS}
        results[base] = dict(scores=metrics, comparisons=changes)
        errors[base] = costs
    cross = {arm: compare(groups, counts, errors["clean"][arm], errors["stock"][arm]) for arm in ARMS}
    return dict(people=len(set(groups)), clips=len(refs), words=sum(counts), **results, clean_vs_stock=cross)


def score(root, path, split, checkpoint_sha256, dataset_sha256, *, balanced=False):
    design = protocol(split, checkpoint_sha256, dataset_sha256, balanced=balanced)
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 8_000_000,
            "Expected an isolated predictions file")
    raw = path.read_bytes()
    packet = json.loads(raw)
    require(isinstance(packet, dict) and set(packet) == {"protocol", "predictions"}
            and prior.encode(packet["protocol"]) == prior.encode(design)
            and isinstance(packet["predictions"], dict) and set(packet["predictions"]) == set(BACKBONES),
            "Wrong panel or checkpoint provenance")
    rows = json.loads(prior.checked(root / f"panel-{split}/index.json", prior.PANELS[split]))
    support, held = ([r for r in rows if r["role"] == key] for key in ("fit", "check"))
    groups, _ = people(support, held)
    outputs = {name: unpack(items, held) for name, items in packet["predictions"].items()}
    # Open the local reference key only after both complete prediction tables pass verification.
    refs = prior.panel_references(root, split, held)
    sizes = [len(few.beam.ev.words(text)) for text in refs]
    short = [i for i, n in enumerate(sizes) if 5 <= n <= 8]
    require((len(groups), len(held), sum(sizes), len(short), sum(sizes[i] for i in short)) == COUNTS[split],
            "Unexpected scoring denominators")
    return dict(protocol=design, predictions_sha256=sha256(raw).hexdigest(), selection=False,
                primary="all.clean.comparisons.attention_vs_projection",
                bootstrap_draws=paired.DRAWS, bootstrap_seed=paired.SEED,
                all=summary(held, refs, outputs, range(len(held))), short=summary(held, refs, outputs, short))


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    jobs = cli.add_subparsers(dest="step", required=True)
    for name in ("predict", "score"):
        sub = jobs.add_parser(name)
        sub.add_argument("--split", choices=tuple(COUNTS), required=True)
        sub.add_argument("--balanced", action="store_true")
        sub.add_argument("--checkpoint-sha256", required=True)
        sub.add_argument("--dataset-sha256", required=True)
        sub.add_argument("--output", type=Path, required=True)
        if name == "predict":
            sub.add_argument("--checkpoint", type=Path, default=CHECKPOINT)
        else:
            sub.add_argument("--root", type=Path, default=prior.OUTPUT)
            sub.add_argument("--predictions", type=Path, required=True)
    args = cli.parse_args()
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a new output file")
    pins = args.split, args.checkpoint_sha256, args.dataset_sha256
    result = (predict(*pins, checkpoint=args.checkpoint, balanced=args.balanced) if args.step == "predict" else
              score(args.root, args.predictions, *pins, balanced=args.balanced))
    data = prior.encode(result)
    with args.output.open("xb") as sink:
        sink.write(data)
    print(args.step, args.split, "verified", sha256(data).hexdigest(), flush=True)
