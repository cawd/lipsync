"""Blinded public SoniSpeech transfer test, one speaker, no exported weights.

On the isolated CUDA worker with the reviewed lm_fusion.py dependencies,
base.pth, prior.pt, lm_en_subword.zip and reserve.tar extracted in /work:
    python -Bu prime/session_transfer.py --public-data-only predict --index-sha256 FULL_INDEX_SHA256

Return session-predictions.json privately. On the original machine:
    python -B prime/session_transfer.py --public-data-only score --reserve /tmp/ls5k/reserve \
        --predictions session-predictions.json --output session-scores.json

The primary contrast is 24 distinct vs 12 repeated, raw width six on all
200. Report the 5–8-word subset, frozen prior and fixed LM comparisons
separately. No post-hoc winner, rescoring rule, cleanup or prompt lookup.
"""
import argparse
from hashlib import sha256
from itertools import product
import json
import os
from pathlib import Path
import re
from types import SimpleNamespace

import torch

if __package__:
    from . import fewshot_study as few, lm_fusion as fusion
else:
    import fewshot_study as few
    import lm_fusion as fusion

SUPPORT = "14f587097a73526a755f23d915a5f4b082c8398ab089f3afe705738b26a5464d"
SOURCE = "a0ffffcb2ca0bccfb5b211fb99e2f89e0ebb3dc07d663e17a64e45054492c841"
ANSWERS = "7da57e20fb2f9bd180fbcf6147b883218637e4150d9025133624ad96cc71f636"
SHORT = "537bb206e704c9aeedb15a63bf87ca751159442489b6218e9e8626cebe7301cc"
ARMS = ("zero", "repeat12", "unique24")
MODES = ("raw", "lm")
KEYS = tuple(f"{arm}_{mode}" for arm in ARMS for mode in MODES)
SESSIONS = (17, 18, 19, 20)
paired = fusion.paired


def require(ok, why):
    if not ok:
        raise ValueError(why)


def encode(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def read(path, expected):
    require(path.is_file() and not path.is_symlink(), "Missing or linked input")
    data = path.read_bytes()
    require(sha256(data).hexdigest() == expected, "Input fingerprint mismatch")
    return json.loads(data)


def protocol(index_sha):
    require(re.fullmatch(r"[a-f0-9]{64}", index_sha) and
            few.RECIPE == ("quick", .00125, False, (), 16) and
            (fusion.WIDTH, fusion.BATCH, fusion.VISUAL_TOP, fusion.LM_WEIGHT) == (6, 6, 9, .3),
            "Unexpected protocol")
    return dict(index_sha256=index_sha, support_sha256=SUPPORT, base_sha256=paired.BASE,
                prior_sha256=paired.PUBLIC_PRIOR, lm_sha256=fusion.WEIGHTS, lm_archive_sha256=fusion.ARCHIVE,
                beam=6, batch=6, visual_top=9, lm_weight=.3, rank=16, lr=.00125, passes=4,
                seed=42, updates_per_fit=96, words_per_fit=648, crop="smoothed", speakers=1,
                frames_per_pass=dict(repeat12=1756, unique24=1720))


def support(rows):
    require(len(rows) == 24 and sha256(encode(rows)).hexdigest() == SUPPORT
            and all(r["role"] == "fit" and re.fullmatch(r"train_\d{5}", r["id"])
                    and r["reference"] for r in rows), "Expected the exact ordered public support set")
    return {"repeat12": rows[:12] * 2, "unique24": rows}


def split(rows):
    require(isinstance(rows, list) and len(rows) == 224, "Incomplete reserve")
    fit, held = rows[:24], rows[24:]
    support(fit)
    required = {"id", "role", "session", "user", "cohort", "view", "frames", "path", "sha256"}
    seen = {r["sha256"] for r in fit}
    for i, r in enumerate(held, 800):
        key = f"test_{i:05}"
        session = i // 50 + 1
        require(set(r) == required and (r["id"], r["role"], r["session"], r["user"], r["cohort"], r["view"])
                == (key, "check", session, str(session), "soni", "smoothed"), "Labeled or wrong check row")
        if r["path"] is None:
            require((r["frames"], r["sha256"]) == (0, None), "Invalid failed track")
        else:
            require(r["path"] == f"reserve/{key}.gray" and type(r["frames"]) is int
                    and 5 <= r["frames"] <= 375 and re.fullmatch(r"[a-f0-9]{64}", r["sha256"])
                    and r["sha256"] not in seen, "Unexpected or repeated recording")
            seen.add(r["sha256"])
    require(any(r["path"] for r in held), "No tracked checks")
    return fit, held


def fit_projections(model, rows):
    """Only the pinned 24 labeled support rows can enter this function."""
    schedules = support(rows)
    clips = few.features(model, rows)
    projection = model.video.proj_encoder
    initial = projection.weight.detach().clone()
    weights = {"zero": None}
    for name, samples in schedules.items():
        features = {r["path"]: clips[r["path"]] for r in samples}
        weights[name] = few.learn(model, features, samples)
        require(torch.equal(projection.weight, initial) and not projection._forward_hooks
                and weights[name].shape == initial.shape and torch.isfinite(weights[name]).all(),
                "Invalid update or changed base projection")
        print("Fitted", name, "96 updates", flush=True)
    return weights


@torch.inference_mode()
def decode(model, lm, held, weights):
    require(all(r["role"] == "check" and "reference" not in r for r in held), "Expected blind checks")
    active = sorted((r for r in held if r["path"]), key=lambda r: r["frames"])
    clips = few.features(model, active)
    readers = {"raw": model, "lm": SimpleNamespace(tokens=model.tokens, video=fusion.with_lm(model.video, lm))}
    predictions = {}
    for arm in ARMS:
        # few.predict installs a temporary projection hook for one batch.
        # The two decoders see identical frames and projection in every arm.
        override = {} if arm == "zero" else {r["user"]: weights[arm] for r in active}
        for mode, reader in readers.items():
            paths = few.predict(reader, clips, active, override, fusion.WIDTH)
            by_id = {r["id"]: paths_ for r, paths_ in zip(active, paths, strict=True)}
            predictions[f"{arm}_{mode}"] = [by_id[r["id"]] if r["path"] else [""] for r in held]
            print("Decoded", arm, mode, len(active), "tracked", flush=True)
    return predictions


def validate(predictions, held, *, keys=KEYS):
    require(set(predictions) == set(keys), "Incomplete comparison")
    for paths in predictions.values():
        require(isinstance(paths, list) and len(paths) == len(held), "Missing predictions")
        for r, choices in zip(held, paths, strict=True):
            require(isinstance(choices, list) and 1 <= len(choices) <= 3 and
                    all(isinstance(c, str) and len(c) <= 2048 for c in choices)
                    and (r["path"] or choices == [""]), "Malformed predictions or nonempty failed track")


def predict(index_sha):
    require(torch.cuda.is_available(), "Prediction requires a public CUDA worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    root = Path("reserve")
    require(fusion.ft.public_path(root) == root.absolute() and
            paired.digest(root / "SOURCE.txt") == SOURCE, "Unexpected public folder")
    design = protocol(index_sha)
    fit, held = split(read(root / "index.json", index_sha))
    files = {r["path"]: 7744 * r["frames"] for r in fit + held if r["path"]}
    require({str(p) for p in root.iterdir()} == set(files) | {"reserve/index.json", "reserve/SOURCE.txt"}
            and all(not Path(k).is_symlink() and Path(k).stat().st_size == size for k, size in files.items()),
            "Incomplete reserve or extra files")
    model = fusion.visual_model()
    lm = fusion.load_lm(Path("lm_en_subword.zip")).cuda()
    weights = fit_projections(model, fit)
    # Held images are first opened only after both fits. No held labels are on the worker.
    hypotheses = decode(model, lm, held, weights)
    validate(hypotheses, held)
    return dict(protocol=design, predictions=hypotheses)


def compare(groups, counts, before, after):
    """Paired session resampling. Four clusters imply only 16 sign assignments."""
    result = paired.compare(groups, counts, before, after)
    for k in ("improved", "hurt"):
        result["sessions_" + k] = result.pop("speakers_" + k)
    delta = [sum(y - x for g, x, y in zip(groups, before, after, strict=True) if g == n) for n in SESSIONS]
    flips = [sum(sign * d for sign, d in zip(signs, delta, strict=True)) for signs in product((-1, 1), repeat=4)]
    result.update(exact_sign_flip_p=sum(abs(x) >= abs(sum(delta)) for x in flips) / len(flips),
                  exact_gained=sum(y == 0 < x for x, y in zip(before, after, strict=True)),
                  exact_lost=sum(x == 0 < y for x, y in zip(before, after, strict=True)))
    return result


def summarize(held, refs, predictions, indices, *, keys=KEYS, contrasts=None):
    groups = [held[i]["session"] for i in indices]
    labels = [refs[i] for i in indices]
    counts = [len(fusion.beam.ev.words(r)) for r in labels]
    results, errors, comparisons = {}, {}, {}
    sessions = {n: {} for n in SESSIONS}
    for key in keys:
        paths = [predictions[key][i] for i in indices]
        results[key], errors[key] = paired.metrics(labels, paths)
        results[key]["marker_mismatch_clips"] = sum(fusion.markers(r) != fusion.markers(p[0])
                                                    for r, p in zip(labels, paths, strict=True))
        for n in SESSIONS:
            selected = [i for i, g in enumerate(groups) if g == n]
            sessions[n][key], _ = paired.metrics([labels[i] for i in selected], [paths[i] for i in selected])
    if contrasts is None:
        contrasts = [(f"{a}_{mode}", f"{b}_{mode}") for mode in MODES
                     for a, b in (("unique24", "repeat12"), ("repeat12", "zero"), ("unique24", "zero"))]
        contrasts += [(arm + "_lm", arm + "_raw") for arm in ARMS]
    for a, b in contrasts:
        comparisons[f"{a}_vs_{b}"] = compare(groups, counts, errors[b], errors[a])
    return dict(clips=len(indices), words=sum(counts), failures=sum(not held[i]["path"] for i in indices),
                scores=results, by_session=sessions, comparisons=comparisons)


def reference_sets(root, held):
    keys = read(root / "sealed/manifest.json", ANSWERS)
    short_ids = read(root / "sealed/short-ids.json", SHORT)
    require([r["id"] for r in held] == [r["id"] for r in keys], "Incorrect check order")
    refs = [r["reference"] for r in keys]
    counts = [len(fusion.beam.ev.words(t)) for t in refs]
    short = [i for i, n in enumerate(counts) if 5 <= n <= 8]
    require([held[i]["id"] for i in short] == short_ids and
            (len(refs), sum(counts), len(short), sum(counts[i] for i in short)) == (200, 2866, 42, 286),
            "Unexpected public denominators")
    return refs, short


def score(root, predictions):
    index_sha = paired.digest(root / "index.json")
    fit, held = split(read(root / "index.json", index_sha))
    data = json.loads(predictions.read_bytes())
    require(set(data) == {"protocol", "predictions"} and data["protocol"] == protocol(index_sha),
            "Unmatched prediction provenance")
    validate(data["predictions"], held)
    refs, short = reference_sets(root, held)
    return dict(protocol=data["protocol"], predictions_sha256=paired.digest(predictions),
                primary="unique24_raw_vs_repeat12_raw", bootstrap_draws=paired.DRAWS, bootstrap_seed=paired.SEED,
                all=summarize(held, refs, data["predictions"], list(range(len(held)))),
                short=summarize(held, refs, data["predictions"], short))


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    commands = cli.add_subparsers(dest="step", required=True)
    worker = commands.add_parser("predict")
    worker.add_argument("--index-sha256", required=True)
    worker.set_defaults(output=Path("session-predictions.json"))
    local = commands.add_parser("score")
    local.add_argument("--reserve", type=Path, default=Path("/tmp/ls5k/reserve"))
    local.add_argument("--predictions", type=Path, required=True)
    local.add_argument("--output", type=Path, required=True)
    args = cli.parse_args()
    os.umask(0o077)
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a fresh output file")
    result = predict(args.index_sha256) if args.step == "predict" else score(args.reserve, args.predictions)
    with args.output.open("xb") as stream:
        stream.write(encode(result))
    print(args.step, "complete", paired.digest(args.output), flush=True)


if __name__ == "__main__":
    main()
