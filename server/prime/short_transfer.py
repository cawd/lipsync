"""Fixed readers on 300 further 5–10 word public utterances from held sessions.

Run after conversation_study in its public-only workspace. Each reader sees
the same 24 optional support clips and all 300 video-only checks. Labels are
used to verify the data and score predictions, never passed to inference.
These are SoniSpeech *training* sessions intentionally excluded from all
prior experiments and from training, not independent speakers. No fitting on
the 300 and no checkpoint selection. Outputs contain no transcripts.
"""
import argparse
import json
import os
from pathlib import Path
import time

import torch

if __package__:
    from . import conversation_study as study, conversation_controls as controls
    from . import conversation_transfer as transfer, conversation_pack as pack
else:
    import conversation_study as study, conversation_controls as controls
    import conversation_transfer as transfer, conversation_pack as pack

session = transfer.session
few = session.few
paired = session.paired
SPECIALIST = "8dbe2ba644ad3e8924a6cf8de0bfc98b4ee41e289ed6849cd0a3e95c6eac688b"
EXTRA = "9612ed74a220dc80b1f6e227eaff298f43aacc4c394c5ce41f1e9ec595e4cdbb"
ARMS = ("prior", "control", "treatment", "specialist")


def separate(rows, support, root):
    ids = set()
    phrases = {pack.normalize(r["reference"]) for r in support}
    recordings = {r["sha256"] for r in support}
    inputs, references = [], []
    for r in rows:
        key = r["id"]
        value = pack.normalize(r["reference"])
        if key in ids or not value or value in phrases:
            raise ValueError("Duplicate or shared prompt")
        ids.add(key)
        phrases.add(value)
        path = root / (key + ".gray")
        sha = paired.digest(path)
        if sha in recordings:
            raise ValueError("Shared recording")
        recordings.add(sha)
        n = int(key.split("_")[1]) // 50 + 1
        inputs.append(dict(id=key, path=str(path), sha256=sha, user=str(n), session=n, role="check",
                           frames=path.stat().st_size // 7744))
        references.append(r["reference"])
    return inputs, references


def inputs():
    support, _ = session.split(session.read(Path("reserve/index.json"), transfer.INDEX))
    folder = Path("continued")
    plan = pack.read_plan(Path("plan.json"))
    summary = pack.verify(study.ft.public_path(folder), plan["sessions"], 624)
    if summary["dataset_sha256"] != EXTRA:
        raise ValueError("Wrong extended cohort")
    study.verified_pack()
    selected = controls.population(folder, 624)
    checks, refs = separate(selected, support, folder)
    return support, checks, refs


def reader(name):
    if name != "specialist":
        return study.load_reader(name)
    from avsr import Recognizer
    base, expert = Path("base.pth"), Path("specialist.pt")
    if paired.digest(base) != paired.BASE or paired.digest(expert) != SPECIALIST:
        raise ValueError("Wrong speaker-specific checkpoint")
    os.environ["LIPSYNC_MODEL"] = str(base.resolve())
    model = Recognizer(training=True)
    few.front.apply_updates(model.video, few.front.load_updates(expert, base))
    model.video.requires_grad_(False).eval().cuda()
    return model


def predictions(model, support, checks):
    samples = session.support(support)["unique24"]
    if len(checks) != 300 or any("reference" in r or r["role"] != "check" for r in checks):
        raise ValueError("Expected 300 video-only queries")
    initial = model.video.proj_encoder.weight.detach().clone()
    proposal = few.learn(model, few.features(model, support), samples)
    if not torch.equal(initial, model.video.proj_encoder.weight) or model.video.proj_encoder._forward_hooks:
        raise ValueError("Support fit changed the base")
    active = sorted(checks, key=lambda r: r["frames"])
    clips = few.features(model, active)
    answers = {}
    for name in transfer.SHOTS:
        override = {} if name == "zero" else {r["user"]: proposal for r in active}
        paths = few.predict(model, clips, active, override, paired.WIDTH)
        by_id = {r["id"]: p for r, p in zip(active, paths, strict=True)}
        answers[name] = [by_id[r["id"]] for r in checks]
    return answers


def evaluate(arm):
    support, checks, refs = inputs()
    outputs = predictions(reader(arm), support, checks)
    session.validate(outputs, checks, keys=transfer.SHOTS)
    return summarize(arm, checks, refs, outputs)


def summarize(arm, checks, refs, outputs):
    counts = [len(paired.beam.ev.words(r)) for r in refs]
    groups = [r["session"] for r in checks]
    if not all(5 <= n <= 10 for n in counts):
        raise ValueError("Unexpected length")
    result = {}
    for name, mask in (("all", list(range(300))), ("short", [i for i, n in enumerate(counts) if n <= 8])):
        labels = [refs[i] for i in mask]
        scores, errors = {}, {}
        for key, paths in outputs.items():
            scores[key], errors[key] = paired.metrics(labels, [paths[i] for i in mask])
        print(json.dumps(dict(arm=arm, subset=name, scores=scores)), flush=True)
        result[name] = dict(scores=scores, errors=errors, sessions=[groups[i] for i in mask],
                            counts=[counts[i] for i in mask])
    return result


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.add_argument("reader", choices=ARMS)
    args = cli.parse_args()
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    os.umask(0o077)
    start = time.monotonic()
    metadata = transfer.protocol(study.OUT / "fit.json")
    result = evaluate(args.reader)
    result.update(arm=args.reader, cohort=EXTRA, protocol=metadata, specialist=SPECIALIST,
                  seconds=round(time.monotonic() - start, 2))
    with Path("short-" + args.reader + ".json").open("xb") as f:
        f.write(session.encode(result))


if __name__ == "__main__":
    main()
