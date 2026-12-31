r"""Public SoniSpeech 24-shot A/B. No trained weights leave this process.

On a fresh H100 worker with session_transfer's public sources, base.pth,
prior.pt, vendor/auto_avsr and the blind reserve/ (no LM archive needed):
    python -Bu prime/lowshot_advance.py --public-data-only predict

Return only lowshot-predictions.json. On the original scoring machine:
    python -B prime/lowshot_advance.py --public-data-only score \
        --reserve /tmp/ls5k/reserve --predictions lowshot-predictions.json

Optional second regression on 300 different utterances. Prepare locally:
    python -B prime/lowshot_advance.py --public-data-only prepare-extra \
        --continued /tmp/ls5k/frontier/conversation-mix/continued --output continued-blind
Send only continued-blind/ for this addition. Use predict --extra and add
--continued /tmp/ls5k/frontier/conversation-mix/continued to the local score.

Primary outcome: paired raw word errors across all 200 previously studied
utterances. Report exact phrases, per-session contrasts and the pre-existing
short subgroup separately. One speaker, four reused sessions. No tuning,
selection, external language model, retrieval, or deployment.

Speaker-conditioned visual features were studied in arXiv:2208.04498 and
arXiv:2409.00986. Here we learn a bounded diagonal transform *inside* every
visual BatchNorm, jointly with the usual projection, with population statistics
fixed. The result folds into existing affine weights before any query is seen.

Protocol 2 restores the historical control verbatim. Both fits use features
from the same length-sorted, zero-padded groups of six. The affine arm must
recompute the group on each step because earlier updates changed the frontend.
Only the selected utterance contributes to the loss. V1 scored each training
clip through the frontend separately, and remains readable for comparison.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import random
import tempfile
import time

import torch
from torch import nn

if __package__:
    from . import session_transfer as session
else:
    import session_transfer as session

INDEX = "f1aca49c40d5c6cbd3fba7a6cfabd2661bc41aabea685c12beb99a5dcf50c70a"
INVENTORY = "4c8f71d1921c44a09d3e2b1e3ac8026621b3875eb038c5402689ff9f9d3ff571"
NOTICE = "1b12a90641ed557a6c7152b9fafc21312b6c0eda55813c5470a9f78646fb1275"
MANIFEST = "93214e488c7fc19fc039c0f0d32fd55c25cebe656b8e0c79fcc3494ef301a868"
ARMS = ("projection", "affine")
LIMIT, RATE = .15, .0025
require, few, ft = session.require, session.few, session.fusion.ft


def protocol(extra=False, *, version=2):
    original = session.protocol(INDEX)
    common = ("index_sha256", "support_sha256", "base_sha256", "prior_sha256",
              "beam", "batch", "rank", "lr", "passes", "seed", "updates_per_fit", "crop", "speakers")
    require(version in (1, 2), "Unknown protocol version")
    method = {} if version == 1 else dict(frontend_batch=6, control="fewshot_study.learn")
    return dict(version=version, arms=list(ARMS), **method, optimizer="AdamW", objective="joint_loss",
                extra_inventory_sha256=INVENTORY if extra else None,
                affine_lr=RATE, affine_limit=LIMIT, affine_parameters=9600,
                augmentation=False, search="raw", train_batch=1, clips=24,
                **{key: original[key] for key in common})


class VisualAffine(nn.Module):
    """In normalized channel units, z -> (1 + g) z + s, before frozen gamma/beta.

    A low-variance channel doesn't need a division by its learned gain.
    A disabled channel stays disabled. Zero deltas reproduce the base exactly.
    """
    def __init__(self, frontend):
        super().__init__()
        require(not any(m.training for m in frontend.modules()) and
                not any(p.requires_grad for p in frontend.parameters()), "Freeze visual reader first")
        self.names = []
        self.deltas = nn.ParameterList()
        for name, module in frontend.named_modules():
            if isinstance(module, (nn.BatchNorm2d, nn.BatchNorm3d)):
                require(module.affine and module.track_running_stats, "Expected fixed visual BatchNorm")
                self.names.append(name)
                self.deltas.append(nn.Parameter(module.weight.new_zeros((2, module.num_features))))
        require(self.names, "No visual normalization layers")

    def folded(self, frontend):
        values = {}
        for name, delta in zip(self.names, self.deltas, strict=True):
            module = frontend.get_submodule(name)
            gain, shift = LIMIT * torch.tanh(delta / LIMIT)
            prefix = name + "." if name else ""
            values[prefix + "weight"] = module.weight * (1 + gain)
            values[prefix + "bias"] = module.bias + module.weight * shift
        return values


def read_support(model, rows):
    """Capture the precise padded inputs used by the historical feature cache."""
    samples = session.support(rows)["unique24"]
    device = model.video.proj_encoder.weight.device
    batches = []

    def capture(_frontend, args):
        batches.append(args[0].detach())

    hook = model.video.frontend.register_forward_pre_hook(capture)
    try:
        clips = few.features(model, samples)
    finally:
        hook.remove()

    # few.features is a stable length sort. The optimizer still shuffles the
    # original enrollment order, including when two lengths are identical.
    ordered = sorted(samples, key=lambda row: row["frames"])
    size = protocol()["frontend_batch"]
    require(len(batches) * size == len(samples) == len(clips), "Unexpected support grouping")
    slots = {}
    for group_index, pixels in enumerate(batches):
        chunk = ordered[group_index * size:(group_index + 1) * size]
        require(pixels.shape[:2] == (size, chunk[-1]["frames"]), "Wrong padded batch shape")
        for offset, row in enumerate(chunk):
            key = row["path"]
            n = row["frames"]
            labels = model.labels(row["reference"]).to(device)
            require(len(clips[key]) == n and 0 < len(labels)
                    and len(labels) + int((labels[1:] == labels[:-1]).sum()) <= n,
                    "Invalid support alignment")
            slots[key] = (pixels, offset, n, labels)
    return clips, [slots[row["path"]] for row in samples]


def check_replay(frontend, visual, rows, clips, pairs):
    """Compare V1 single-clip drift, then enforce V2 zero-delta bit parity."""
    grouped = {}
    changed = 0
    maximum = 0.
    for row, (pixels, offset, n, _) in zip(rows, pairs, strict=True):
        key = id(pixels)
        if key not in grouped:
            # Use the same grad-enabled path as fitting, retaining no graph.
            grouped[key] = torch.func.functional_call(frontend, visual.folded(frontend), (pixels,)).detach()
        cached = clips[row["path"]]
        require(torch.equal(grouped[key][offset, :n], cached), "Initial affine features differ from control")
        with torch.no_grad():
            single = frontend(pixels[offset:offset+1, :n].clone())[0]
            difference = float((single - cached).abs().max())
            changed += int(difference != 0)
            maximum = max(maximum, difference)
    print("Zero-delta grouped parity verified. Single-clip drift:", changed,
          "of", len(pairs), "changed, max abs", maximum, flush=True)


def fit(video, pairs, visual, adapter_type):
    """One loss per step. BatchNorm statistics are read-only even during training."""
    design = protocol()
    require(len(pairs) == design["clips"], "Invalid support size")
    require(not any(p.requires_grad for p in video.parameters()) and not video.training, "Unfrozen base")
    layer = video.proj_encoder
    torch.manual_seed(design["seed"])
    adapter = adapter_type(layer, rank=design["rank"]).to(layer.weight.device)
    require(sum(p.numel() for p in visual.parameters()) == design["affine_parameters"],
            "Unexpected visual architecture")
    groups = [dict(params=list(adapter.parameters()), lr=design["lr"]),
              dict(params=list(visual.parameters()), lr=RATE)]
    optimizer = torch.optim.AdamW(groups, fused=layer.weight.is_cuda)
    rng = random.Random(design["seed"])
    order = list(range(len(pairs)))
    hook = layer.register_forward_hook(lambda _, args, result: result + adapter(args[0]))
    try:
        steps = 0
        for epoch in range(design["passes"]):
            rng.shuffle(order)
            total = 0.
            for index in order:
                pixels, offset, frames, target = pairs[index]
                optimizer.zero_grad(set_to_none=True)
                overrides = visual.folded(video.frontend)
                features = torch.func.functional_call(video.frontend, overrides, (pixels,))
                loss = ft.joint_loss(video, [(features[offset, :frames].clone(), target)])
                loss.backward()
                # Preserve projection clipping independently of the new gradients.
                for group in groups:
                    nn.utils.clip_grad_norm_(group["params"], 1., error_if_nonfinite=True)
                optimizer.step()
                total += float(loss.detach())
                steps += 1
            print("affine pass", epoch + 1, "loss", round(total / len(pairs), 5), flush=True)
        require(steps == design["updates_per_fit"], "Incomplete fit")
        with torch.no_grad():
            projection = layer.weight + adapter.up.weight @ adapter.down.weight
            changes = visual.folded(video.frontend)
            require(all(t.isfinite().all() for t in (projection, *changes.values())), "Nonfinite update")
            require(any(not torch.equal(v, video.frontend.get_parameter(k)) for k, v in changes.items()),
                    "Missing visual update")
            return projection, changes
    finally:
        hook.remove()


def fit_both(model, support, adapter_type):
    start = time.monotonic()
    clips, pairs = read_support(model, support)
    control = few.learn(model, clips, support)
    require(control.shape == model.video.proj_encoder.weight.shape and control.isfinite().all()
            and not model.video.proj_encoder._forward_hooks, "Invalid historical fit")
    print("projection fit seconds", round(time.monotonic() - start, 2), flush=True)
    visual = VisualAffine(model.video.frontend)
    check_replay(model.video.frontend, visual, support, clips, pairs)
    start = time.monotonic()
    affine = fit(model.video, pairs, visual, adapter_type)
    print("affine fit seconds", round(time.monotonic() - start, 2), flush=True)
    return {"projection": (control, {}), "affine": affine}


@torch.no_grad()
def decode(model, held, projection, changes):
    require(len(held) in (200, 300) and all(r["role"] == "check" and "reference" not in r for r in held),
            "Expected blinded checks")
    frontend = model.video.frontend
    original = {name: frontend.get_parameter(name).clone() for name in changes}
    active = sorted((r for r in held if r["path"]), key=lambda r: r["frames"])
    try:
        for key, value in changes.items():
            frontend.get_parameter(key).copy_(value)
        # A cache from the other visual path would silently invalidate the test.
        features = few.features(model, active)
        updates = {row["user"]: projection for row in active}
        paths = few.predict(model, features, active, updates, session.fusion.WIDTH)
        by_id = {row["id"]: choices for row, choices in zip(active, paths, strict=True)}
        return [by_id[row["id"]] if row["path"] else [""] for row in held]
    finally:
        for key, value in original.items():
            frontend.get_parameter(key).copy_(value)


def reserve():
    root = Path("reserve")
    require(not root.is_symlink() and session.paired.digest(ft.public_path(root) / "SOURCE.txt") == session.SOURCE,
            "Expected public reserve")
    support, held = session.split(session.read(root / "index.json", INDEX))
    files = {r["path"]: 7744 * r["frames"] for r in support + held if r["path"]}
    require({str(p) for p in root.iterdir()} == set(files) | {"reserve/index.json", "reserve/SOURCE.txt"}
            and all(not Path(k).is_symlink() and Path(k).stat().st_size == size for k, size in files.items()),
            "Incomplete or unblinded reserve")
    return support, held


def extra_rows(root):
    """Reproduce the continued cohort directly from unlabeled crop metadata."""
    require(not root.is_symlink() and session.paired.digest(ft.public_path(root) / "SOURCE.txt") == NOTICE,
            "Unexpected additional cohort")
    inventory = session.read(root / "inventory.json", INVENTORY)
    accepted = [r for s in inventory for r in s["rows"] if "excluded" not in r]
    # Only the first 624 successful cues were published. Discard unused successes.
    rows = []
    for note in accepted[324:624]:
        key = note["id"]
        group = int(key.split("_")[1]) // 50 + 1
        rows.append(dict(id=key, session=group, role="check", user=str(group),
                         path=str(root / (key + ".gray")), sha256=note["sha256"], frames=note["frames"]))
    require(len(rows) == len({r["sha256"] for r in rows}) == 300 and
            len({r["session"] for r in rows}) == 26, "Incorrect additional cohort")
    return rows


def prepare_extra(root, output):
    rows = extra_rows(root)
    require(not output.exists() and not output.is_symlink(), "Choose a new output")
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        folder = Path(tmp) / "ready"
        folder.mkdir()
        for row in rows:
            path = Path(row["path"])
            require(path.is_file() and not path.is_symlink(), "Missing additional clip")
            data = path.read_bytes()
            require(sha256(data).hexdigest() == row["sha256"] and len(data) == 7744 * row["frames"],
                    "Changed additional clip")
            (folder / path.name).write_bytes(data)
        for name in ("SOURCE.txt", "inventory.json"):
            (folder / name).write_bytes((root / name).read_bytes())
        folder.rename(output)


def blind_extra(reserved):
    root = Path("continued-blind")
    rows = extra_rows(root)
    require({str(p) for p in root.iterdir()} == {r["path"] for r in rows} |
            {"continued-blind/inventory.json", "continued-blind/SOURCE.txt"}
            and all(p.is_file() and not p.is_symlink() for p in root.iterdir()),
            "Incomplete or unblinded additional cohort")
    require({r["sha256"] for r in rows}.isdisjoint(r["sha256"] for r in reserved),
            "Additional cohort overlaps reserve")
    return rows


def predict(extra=False):
    require(torch.cuda.is_available(), "Requires public CUDA worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    support, held = reserve()
    later = blind_extra(support + held) if extra else None
    model = session.fusion.visual_model()
    from avsr import ProjectionAdapter
    fitted = fit_both(model, support, ProjectionAdapter)
    # No query pixels have been opened until both models are frozen.
    predictions = {arm: decode(model, held, *fitted[arm]) for arm in ARMS}
    session.validate(predictions, held, keys=ARMS)
    packet = dict(protocol=protocol(extra), predictions=predictions)
    if extra:
        packet["extra"] = {arm: decode(model, later, *fitted[arm]) for arm in ARMS}
        session.validate(packet["extra"], later, keys=ARMS)
    return packet


def extra_score(folder, predictions):
    rows = extra_rows(folder)
    session.validate(predictions, rows, keys=ARMS)
    labels = session.read(folder / "manifest.json", MANIFEST)[-300:]
    require([r["id"] for r in labels] == [r["id"] for r in rows], "Incorrect additional order")
    refs = [r["reference"] for r in labels]
    counts = [len(session.paired.beam.ev.words(ref)) for ref in refs]
    require(all(5 <= n <= 10 for n in counts), "Unexpected utterance length")

    def metrics(indices):
        scores, costs = {}, {}
        for arm, outputs in predictions.items():
            scores[arm], costs[arm] = session.paired.metrics([refs[i] for i in indices],
                                                           [outputs[i] for i in indices])
        stats = session.paired.compare([rows[i]["session"] for i in indices], [counts[i] for i in indices],
                                       costs["projection"], costs["affine"])
        for name in ("improved", "hurt"):
            stats["sessions_" + name] = stats.pop("speakers_" + name)
        return dict(scores=scores, comparisons=dict(affine_vs_projection=stats))

    return dict(all=metrics(range(300)), short=metrics([i for i, n in enumerate(counts) if n <= 8]))


def score(root, path, continued=None):
    _, held = session.split(session.read(root / "index.json", INDEX))
    data = path.read_bytes()
    packet = json.loads(data)
    keys = {"protocol", "predictions"} | ({"extra"} if continued else set())
    version = packet.get("protocol", {}).get("version")
    require(set(packet) == keys and packet["protocol"] == protocol(continued is not None, version=version),
            "Wrong prediction provenance")
    session.validate(packet["predictions"], held, keys=ARMS)
    extra = extra_score(continued, packet["extra"]) if continued else None
    refs, short = session.reference_sets(root, held)

    def metrics(indices):
        return session.summarize(held, refs, packet["predictions"], indices, keys=ARMS,
                                 contrasts=[("affine", "projection")])

    results = metrics(range(len(held)))
    control = results["scores"]["projection"]
    return dict(protocol=packet["protocol"], extra=extra, predictions_sha256=sha256(data).hexdigest(),
                primary="all.affine_vs_projection", selection=False, all=results, short=metrics(short),
                historical_control_reproduced=(control["errors"], control["exact"]) == (1474, 6))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    modes = cli.add_subparsers(dest="step", required=True)
    prepare = modes.add_parser("prepare-extra")
    prepare.add_argument("--continued", type=Path, required=True)
    prepare.add_argument("--output", type=Path, default=Path("continued-blind"))
    worker = modes.add_parser("predict")
    worker.add_argument("--extra", action="store_true")
    worker.set_defaults(output=Path("lowshot-predictions.json"))
    local = modes.add_parser("score")
    local.add_argument("--reserve", type=Path, required=True)
    local.add_argument("--predictions", type=Path, required=True)
    local.add_argument("--continued", type=Path)
    local.add_argument("--output", type=Path, default=Path("lowshot-scores.json"))
    args = cli.parse_args()
    os.umask(0o077)
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a new output")
    if args.step == "prepare-extra":
        prepare_extra(args.continued, args.output)
        print("Prepared 300 checks without transcripts", flush=True)
        raise SystemExit(0)
    result = predict(args.extra) if args.step == "predict" else score(args.reserve, args.predictions, args.continued)
    with args.output.open("xb") as out:
        out.write(session.encode(result))
    print(args.step, "verified", session.paired.digest(args.output), flush=True)
