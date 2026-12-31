"""Blinded public hidden-unit scaling benchmark, raw six-wide decoding.

Run predict in a fresh public-only CUDA workspace and score on the machine
with the sealed keys. Start with --split dev. The optional later replay can
write a separate reserve packet from exactly the same fits without scoring it.
See docs/research/visual-style.md for commands and the frozen advancement rule.
"""
import argparse
from hashlib import sha256
import json
import math
import os
from pathlib import Path
from time import monotonic

import torch

if __package__:
    from . import hidden_scaling as scaling, reader_average as study
else:
    import hidden_scaling as scaling
    import reader_average as study

clean, depth, session, tal, require = study.clean, study.depth, study.session, study.tal, study.require
paired, cohort = session.paired, depth.cohort
# People, clips, words, 5–8 word clips and words.
COUNTS = {**clean.COUNTS, "later": (1, 300, 2426, 163, 1117),
          "days": (1, 82, 851, 46, 335), "reserve": (1, 200, 2866, 42, 286)}
CONTINUED = Path("frontier/conversation-mix/continued")


def design(split, seed=42):
    require(split in COUNTS and seed in study.SEEDS and session.fusion.WIDTH == 6
            and clean.RECIPES["attention"] == ("attention", .00125, False, tuple(range(12)), 16)
            and scaling.ARMS == ("ordinary", "small", "scaled")
            and set(scaling.QV) == clean.QV and scaling.PROJECTION == depth.PROJECTION,
            "Unexpected public scaling study")
    panel = split in clean.COUNTS
    if panel:
        inputs = dict(index_sha256=clean.prior.PANELS[split])
    elif split == "days":
        inputs = dict(index_sha256=tal.INDEX, support_sha256=tal.SUPPORT)
    else:
        inputs = dict(index_sha256=cohort.INDEX, support_sha256=session.SUPPORT)
        if split == "later":
            inputs["continued_sha256"] = cohort.INVENTORY
    people, clips, words, short, short_words = COUNTS[split]
    shots = 4 if panel else 24
    recipe = scaling.protocol(seed)
    require(recipe["passes"] == 4 and recipe["extra_parameters"] ==
            dict(ordinary=147456, small=73728, scaled=147456), "Changed adaptation budget")
    return dict(version=1, split=split, inputs=inputs, people=people, clips=clips, words=words,
                short=short, short_words=short_words, prior=clean.prior_spec(study.CHECKPOINT, study.DATA),
                shots=shots, updates=4*shots, recipe=recipe, decoder="raw", beam=6, batch=6,
                arms=[*scaling.ARMS, "swapped" if panel else "stock", "replay"],
                replay="clean personal_study.fit QV4", donor=recipe["donor"] if panel else None)


def inputs(split, root=None):
    """Pinned worker inventories, or local blind metadata when root is given."""
    if split in clean.COUNTS:
        if root is None:
            return clean.prior.panel(Path.cwd(), split)
        rows = session.read(root / f"clean-prior/panel-{split}/index.json", clean.prior.PANELS[split])
        return tuple([r for r in rows if r["role"] == role] for role in ("fit", "check"))
    if split == "days":
        return tal.reserve() if root is None else tal.split(session.read(root / "tal-sessions/index.json", tal.INDEX))
    require(split in ("later", "reserve"), "Unknown public cohort")
    fit, held = (cohort.reserve() if root is None else
                 session.split(session.read(root / "reserve/index.json", cohort.INDEX)))
    if split == "later":
        held = cohort.blind_extra(fit + held) if root is None else cohort.extra_rows(root / CONTINUED)
    return fit, held


def partition(split, support, held):
    people, clips = COUNTS[split][:2]
    require(len(held) == clips and all(r["role"] == "check" and "reference" not in r for r in held)
            and all(r["role"] == "fit" and r["reference"] and r["path"] for r in support)
            and len({r["id"] for r in support + held}) == len(support + held),
            "Incorrect or unblinded cohort")
    if split in clean.COUNTS:
        groups, donors = clean.people(support, held)
        require(len(groups) == people and all(r["cohort"] == split for r in support + held),
                "Mismatched TaL80 panel")
        checks = {u: sorted((r for r in held if r["user"] == u), key=lambda r: (r["frames"], r["id"]))
                  for u in groups}
        return groups, donors, checks
    # A session ID is not a speaker ID in either single-person cohort.
    require(len(support) == 24, "Wrong enrollment size")
    return {"single": support}, {}, {"single": held}


def examples(model, rows):
    require(len(rows) in (4, 24) and all(r["role"] == "fit" and r["reference"] for r in rows),
            "Expected enrollment only")
    cache = depth.few.features(model, rows)
    samples = []
    for r in rows:
        x = cache[r["path"]]
        y = model.labels(r["reference"]).to(x.device)
        require(x.ndim == 2 and len(x) == r["frames"] and not x.requires_grad
                and y.ndim == 1 and 0 < len(y) <= len(x) - int((y[1:] == y[:-1]).sum()),
                "Invalid unpadded support or CTC alignment")
        samples.append((x, y, x))
    return samples


def reference(model, rows, seed):
    # Import after day.stock has set the vendor directory.
    from personal_study import fit
    weights = fit(model, rows, range(len(rows)), clean.RECIPES["attention"], seed=seed, epochs=4)
    require(weights.keys() == clean.QV | {depth.PROJECTION}, "Incomplete ordinary reference")
    return weights


def frozen(model):
    video = model.video
    require(all(not p.requires_grad for p in video.parameters()) and
            all(not m.training and not m._forward_hooks and not m._forward_pre_hooks
                for m in video.modules()), "Mutable reader or leftover hooks")
    return [(id(p), p._version) for p in video.parameters()]


def prepare(model, stock, groups, seed):
    """Finish all independent support fits before extracting any query features."""
    fits, trace = {}, []
    initial = frozen(model)
    stock_initial = frozen(stock) if stock is not None else None
    for user, rows in groups.items():
        start = monotonic()
        samples = examples(model, rows)
        own = {arm: scaling.fit_compact(model, samples, arm, seed=seed) for arm in scaling.ARMS}
        own["replay"] = reference(model, samples, seed)
        if stock is not None:
            own["stock"] = reference(stock, examples(stock, rows), seed)
            require(frozen(stock) == stock_initial, "Stock fit changed the reader")
        require(frozen(model) == initial, "Fit changed the reader")
        ordinary = scaling.materialize(model, own["ordinary"])
        difference = torch.stack([(v - own["replay"][k]).abs().max() for k, v in ordinary.items()])
        gains = torch.stack([(v - 1).abs().max() for v in own["scaled"].scales.values()])
        record = dict(qv4_max_abs_difference=float(difference.max()), max_gain_change=float(gains.max()),
                      fit_seconds=round(monotonic() - start, 6))
        fits[user] = own
        trace.append(record)
        print("Fitted", len(fits), record, flush=True)
    return fits, trace


def weights(model, fits, user, arm, donors):
    if arm in ("replay", "stock"):
        return fits[user][arm]
    if arm == "swapped":
        return scaling.materialize(model, fits[user]["scaled"], donor=fits[donors[user]]["scaled"])
    return scaling.materialize(model, fits[user][arm])


def evaluate(model, stock, spec, held, fits, trace, donors, checks, device):
    require(checks.keys() == fits.keys() and
            ((stock is None and "swapped" in spec["arms"] and donors.keys() == fits.keys()
              and set(donors.values()) == fits.keys() and all(u != v for u, v in donors.items()))
             or (stock is not None and "stock" in spec["arms"] and not donors)),
            "Mismatched donor or support")
    table = {r["id"]: dict(id=r["id"]) for r in held}
    start = monotonic()
    for user, rows in checks.items():
        for arm in spec["arms"]:
            reader = stock if arm == "stock" else model
            update = weights(reader, fits, user, arm, donors)
            # depth.decode scopes every override, including feed-forward matrices, to this call.
            paths = depth.decode(reader, rows, {arm: update}, arms=(arm,))[arm]
            del update
            for r, choices in zip(rows, paths, strict=True):
                table[r["id"]][arm] = choices
    packet = dict(design=spec, device=device, trace=trace, seconds=round(monotonic()-start, 6),
                  predictions=[table[r["id"]] for r in held])
    parse(packet, spec, held)
    return packet


def predict(split, seed=42, also_reserve=False):
    require(torch.cuda.is_available() and (not also_reserve or split == "later"), "Expected public CUDA run")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    spec = design(split, seed)
    support, held = inputs(split)
    groups, donors, checks = partition(split, support, held)
    model = study.reader("clean")
    stock = None if split in clean.COUNTS else study.reader("stock")
    fits, trace = prepare(model, stock, groups, seed)
    device = torch.cuda.get_device_name()
    yield evaluate(model, stock, spec, held, fits, trace, donors, checks, device)
    if also_reserve:
        again, held = inputs("reserve")
        require(again == support, "Different enrollment on reserve")
        _, donors, checks = partition("reserve", again, held)
        yield evaluate(model, stock, design("reserve", seed), held, fits, trace, donors, checks, device)


def parse(packet, spec, held):
    require(isinstance(packet, dict) and set(packet) == {"design", "device", "trace", "seconds", "predictions"}
            and session.encode(packet["design"]) == session.encode(spec)
            and isinstance(packet["device"], str) and packet["device"].startswith("NVIDIA ")
            and type(packet["seconds"]) in (int, float) and 0 < packet["seconds"] < math.inf
            and isinstance(packet["trace"], list) and len(packet["trace"]) == spec["people"]
            and len(held) == spec["clips"], "Wrong study, device or cohort")
    for row in packet["trace"]:
        require(isinstance(row, dict) and set(row) == {"qv4_max_abs_difference", "max_gain_change", "fit_seconds"}
                and all(type(v) in (int, float) and math.isfinite(v) for v in row.values())
                and row["fit_seconds"] > 0 and row["qv4_max_abs_difference"] >= 0
                and 0 < row["max_gain_change"] < 1, "Invalid training trace")
    return clean.unpack(packet["predictions"], held, keys=spec["arms"])


def references(root, split, held):
    """Local only, after the entire prediction table and provenance have passed."""
    if split in clean.COUNTS:
        return clean.prior.panel_references(root / "clean-prior", split, held)
    if split == "days":
        return tal.reference_sets(root / "tal-sessions", held)[0]
    if split == "reserve":
        return session.reference_sets(root / "reserve", held)[0]
    require(split == "later", "Unexpected reference set")
    labels = session.read(root / CONTINUED / "manifest.json", cohort.MANIFEST)[-300:]
    require([r["id"] for r in labels] == [r["id"] for r in held], "Unexpected continuation order")
    return [r["reference"] for r in labels]


def compare(panel, groups, sizes, after, before):
    if panel:
        return clean.compare(groups, sizes, after, before)
    # The later panel has 26 sessions. Avoid enumerating all 2**26 sign flips.
    result = paired.compare(groups, sizes, before, after)
    for key in ("improved", "hurt"):
        result["sessions_" + key] = result.pop("speakers_" + key)
    result.update(exact_gained=sum(a == 0 < b for a, b in zip(after, before, strict=True)),
                  exact_lost=sum(b == 0 < a for a, b in zip(after, before, strict=True)))
    return result


def summary(split, held, refs, outputs, indices):
    panel = split in clean.COUNTS
    groups = [held[i]["user" if panel else "session"] for i in indices]
    labels = [refs[i] for i in indices]
    sizes = [len(paired.beam.ev.words(text)) for text in labels]
    scores, costs = {}, {}
    for name, paths in outputs.items():
        scores[name], costs[name] = paired.metrics(labels, [paths[i] for i in indices])
    changes = {"scaled_vs_" + name: compare(panel, groups, sizes, costs["scaled"], costs[name])
               for name in scores if name not in ("scaled", "replay")}
    return dict(unit="speaker" if panel else "session", groups=len(set(groups)), clips=len(labels),
                words=sum(sizes), scores=scores, comparisons=changes)


def advances(split, full, mismatches):
    """Screen on the complete panel only. Short subsets and best-of-three are descriptive."""
    scores = full["scores"]
    if mismatches or scores["scaled"]["errors"] >= scores["small"]["errors"]:
        return False
    if split in clean.COUNTS:
        delta = full["comparisons"]["scaled_vs_ordinary"]
        return (scores["scaled"]["errors"] < min(scores[k]["errors"] for k in ("ordinary", "swapped"))
                and scores["scaled"]["exact"] >= scores["ordinary"]["exact"]
                and delta["speakers_improved"] > delta["speakers_hurt"])
    minimum = 25 if split == "later" else 1
    return all(scores[k]["errors"] - scores["scaled"]["errors"] >= minimum
               and scores["scaled"]["exact"] >= scores[k]["exact"] for k in ("ordinary", "stock"))


def score(root, path, split, seed=42):
    spec = design(split, seed)
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 8_000_000,
            "Expected isolated predictions")
    raw = path.read_bytes()
    packet = json.loads(raw)
    require(session.encode(packet) == raw, "Expected canonical worker payload")
    support, held = inputs(split, root)
    partition(split, support, held)
    outputs = parse(packet, spec, held)
    replay = list(zip(outputs["ordinary"], outputs["replay"], strict=True))
    mismatches = sum(a[0] != b[0] for a, b in replay)
    refs = references(root, split, held)
    sizes = [len(paired.beam.ev.words(text)) for text in refs]
    short = [i for i, n in enumerate(sizes) if 5 <= n <= 8]
    require((len(refs), sum(sizes), len(short), sum(sizes[i] for i in short)) == COUNTS[split][1:],
            "Unexpected scoring denominators")
    full = summary(split, held, refs, outputs, range(len(held)))
    return dict(design=spec, predictions_sha256=sha256(raw).hexdigest(), device=packet["device"],
                trace=packet["trace"], seconds=packet["seconds"], primary="all.comparisons.scaled_vs_ordinary",
                bootstrap_draws=paired.DRAWS, bootstrap_seed=paired.SEED, replay_first_changed=mismatches,
                replay_beams_changed=sum(a != b for a, b in replay), advance=advances(split, full, mismatches),
                all=full, short=summary(split, held, refs, outputs, short))


def main():
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    jobs = cli.add_subparsers(dest="step", required=True)
    for name in ("predict", "score"):
        sub = jobs.add_parser(name)
        sub.add_argument("--split", choices=tuple(COUNTS), required=True)
        sub.add_argument("--seed", type=int, choices=study.SEEDS, default=42)
        sub.add_argument("--output", type=Path, required=True)
        if name == "predict":
            sub.add_argument("--also-reserve-output", type=Path)
        else:
            sub.add_argument("--root", type=Path, default=Path("/tmp/ls5k"))
            sub.add_argument("--predictions", type=Path, required=True)
    args = cli.parse_args()
    other = getattr(args, "also_reserve_output", None)
    targets = [args.output]
    if other is not None:
        require(args.split == "later" and other.resolve() != args.output.resolve(), "Expected distinct later and reserve outputs")
        targets.append(other)
    require(all(not p.exists() and not p.is_symlink() for p in targets), "Choose new output files")
    packets = (predict(args.split, args.seed, other is not None) if args.step == "predict" else
               [score(args.root, args.predictions, args.split, args.seed)])
    for path, packet in zip(targets, packets, strict=True):
        data = session.encode(packet)
        with path.open("xb") as sink:
            sink.write(data)
        print(args.step, packet["design"]["split"], "verified", sha256(data).hexdigest(), flush=True)
        if args.step == "score":
            print("advance", packet["advance"], "replay changes", packet["replay_first_changed"],
                  [(k, v["errors"], v["exact"]) for k, v in packet["all"]["scores"].items()])


if __name__ == "__main__":
    main()
