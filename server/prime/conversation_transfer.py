"""Short-message follow-up, for the fixed SoniSpeech sessions 017–020.

After conversation_study on the public worker (no evaluation answers):
    python -Bu prime/conversation_transfer.py --public-data-only predict
Score on the machine holding the answer key and the earlier blinded output:
    python -Bu prime/conversation_transfer.py --public-data-only score \
        --original OLD/session-predictions.json --fit GPU/fit.json \
        --predictions GPU/conversation-predictions.json --reserve PATH --output report.json

The short subset was identified before the first study, but its poor results
motivated this intervention. Treat this evaluation as a same-person regression
test. Consult the TaL results separately for transfer to other speakers.
"""
import argparse
import json
import os
from pathlib import Path
import re
import time

import torch

if __package__:
    from . import session_transfer as session, conversation_pack as pack
else:
    import session_transfer as session
    import conversation_pack as pack

INDEX = "f1aca49c40d5c6cbd3fba7a6cfabd2661bc41aabea685c12beb99a5dcf50c70a"
ORIGINAL = "bdd6c391ba5fc7cac457093a19d41166a355740a4576055f2e0f641c18cecc1f"
MODELS = ("control", "treatment")
SHOTS = ("zero", "unique24")
KEYS = tuple(f"{arm}_{n}" for arm in MODELS for n in SHOTS)
CONTRASTS = [(a + "_" + n, b + "_" + n) for n in SHOTS
             for a, b in (("treatment", "control"), ("treatment", "prior"), ("control", "prior"))]
require, few, digest = session.require, session.few, session.paired.digest


def protocol(fit):
    metadata = json.loads(fit.read_bytes())
    packets = metadata.get("packets", {})
    require(set(packets) == set(MODELS) and len(set(packets.values())) == len(MODELS)
            and all(re.fullmatch("[a-f0-9]{64}", value) for value in packets.values()),
            "Missing or identical fits")
    base = session.protocol(INDEX)
    return dict(index_sha256=INDEX, plan_sha256=pack.PLAN, original_sha256=ORIGINAL,
                fit_sha256=digest(fit), packets=packets, search="raw",
                **{k: base[k] for k in ("support_sha256", "base_sha256", "prior_sha256",
                                       "beam", "batch", "rank", "lr", "passes", "seed",
                                       "updates_per_fit", "crop", "speakers")})


def predict_arm(model, fit, held):
    samples = session.support(fit)["unique24"]
    require(len(held) == 200 and all(row["role"] == "check" and "reference" not in row for row in held),
            "Expected exactly 200 blinded checks")
    initial = model.video.proj_encoder.weight.detach().clone()
    update = few.learn(model, few.features(model, fit), samples)
    require(torch.equal(initial, model.video.proj_encoder.weight) and not model.video.proj_encoder._forward_hooks
            and initial.shape == update.shape and torch.isfinite(update).all(), "Invalid fitted reader")
    active = sorted((r for r in held if r["path"]), key=lambda r: r["frames"])
    clips = few.features(model, active)
    output = {}
    for name in SHOTS:
        projections = {} if name == "zero" else {r["user"]: update for r in active}
        paths = few.predict(model, clips, active, projections, session.fusion.WIDTH)
        require(not model.video.proj_encoder._forward_hooks, "Leaked projection override")
        ordered = {r["id"]: p for r, p in zip(active, paths, strict=True)}
        output[name] = [ordered[r["id"]] if r["path"] else [""] for r in held]
    return output


def predict():
    import conversation_study as study
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    root = Path("reserve")
    require(torch.cuda.is_available() and not root.is_symlink()
            and digest(root / "SOURCE.txt") == session.SOURCE, "Expected a public worker")
    fit, held = session.split(session.read(root / "index.json", INDEX))
    require({r["path"] for r in fit + held if r["path"]} | {"reserve/index.json", "reserve/SOURCE.txt"}
            == {str(p) for p in root.iterdir() if p.is_file() and not p.is_symlink()}
            and all(p.is_file() and not p.is_symlink() for p in root.iterdir()), "Unexpected public files")
    recipe = protocol(study.OUT / "fit.json")
    predictions = {}
    for name in MODELS:
        started = time.monotonic()
        results = predict_arm(study.load_reader(name), fit, held)
        predictions.update({f"{name}_{n}": p for n, p in results.items()})
        print(name, "complete in", round(time.monotonic() - started, 2), "seconds", flush=True)
    session.validate(predictions, held, keys=KEYS)
    return dict(protocol=recipe, predictions=predictions)


def score(root, original, fit, predictions):
    _, held = session.split(session.read(root / "index.json", INDEX))
    baseline = session.read(original, ORIGINAL)
    require(baseline["protocol"] == session.protocol(INDEX), "Mismatched baseline")
    session.validate(baseline["predictions"], held)
    data = json.loads(predictions.read_bytes())
    require(set(data) == {"protocol", "predictions"} and data["protocol"] == protocol(fit),
            "Unmatched output provenance")
    session.validate(data["predictions"], held, keys=KEYS)
    paths = {f"prior_{n}": baseline["predictions"][n + "_raw"] for n in SHOTS}
    paths.update(data["predictions"])
    refs, short = session.reference_sets(root, held)

    def report(indices):
        return session.summarize(held, refs, paths, indices, keys=tuple(paths), contrasts=CONTRASTS)

    return dict(protocol=data["protocol"], predictions_sha256=digest(predictions),
                primary="short.treatment_unique24_vs_control_unique24",
                all=report(list(range(len(held)))), short=report(short))


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    sub = cli.add_subparsers(dest="step", required=True)
    sub.add_parser("predict").set_defaults(output=Path("conversation-predictions.json"))
    local = sub.add_parser("score")
    for name in ("reserve", "original", "fit", "predictions", "output"):
        local.add_argument("--" + name, type=Path, required=True)
    args = cli.parse_args()
    os.umask(0o077)
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a new output")
    output = predict() if args.step == "predict" else score(args.reserve, args.original, args.fit, args.predictions)
    with args.output.open("xb") as f:
        f.write(session.encode(output))
    print(args.step, "verified", digest(args.output), flush=True)


if __name__ == "__main__":
    main()
