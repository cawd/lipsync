"""Fixed public study of extra conversational training vs matched TaL repeats.

From /work with the verified conversation/ pack, plan.json, extracted study.tar,
base.pth, prior.pt, Auto-AVSR vendor files and the intermediate_ctc scripts:

    python -Bu prime/conversation_study.py --public-data-only

Both fits finish before any evaluation. Both TaL splits are reused regression
checks. No checkpoint selection. Only aggregate metrics leave the decoder.
Use load_reader("prior" | "control" | "treatment") in separate GPU studies
in the same workspace. Keep the two temporary research packets on that worker.
SoniSpeech training and evaluation use one speaker in different sessions.
"""
import argparse
from collections import Counter
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import random
import re
import time
from types import SimpleNamespace

import torch

if __package__:
    from . import conversation_pack as pack
    from . import intermediate_ctc as continuation
else:
    import conversation_pack as pack
    import intermediate_ctc as continuation

public, paired = continuation.public, continuation.paired
ft, beam = continuation.ft, continuation.beam
OUT = Path("conversation-study")
ARMS = ("control", "treatment")
SEED, EPOCHS, BATCH, LR = 42, 4, 6, 4e-6
TAL, SONI, QUOTA = 555, 300, 150
STEPS = EPOCHS * ((TAL + QUOTA + BATCH - 1) // BATCH)
LAYERS = list(range(12))


def schedule(arm):
    """Same shuffled slots. Rotate one permutation of each quota population."""
    if arm not in ARMS:
        raise ValueError("Unknown training arm")
    pool = list(range(TAL if arm == "control" else SONI))
    random.Random(SEED + 1001).shuffle(pool)
    order, views = random.Random(SEED), random.Random(SEED + 1)
    for epoch in range(EPOCHS):
        slots = [(False, i) for i in range(TAL)]
        slots += [(True, pool[(epoch * QUOTA + i) % len(pool)]) for i in range(QUOTA)]
        order.shuffle(slots)
        # A longer quota clip can consume more masking draws. Isolate each
        # presentation so flips and masks on every shared clip still match.
        yield [(extra, i, views.getrandbits(64)) for extra, i in slots]


def configuration(summary):
    return dict(version=1, base_sha256=paired.BASE, initial_sha256=paired.PUBLIC_PRIOR,
                train_sha256=paired.TRAIN, plan_sha256=pack.PLAN,
                conversation_sha256=summary["dataset_sha256"],
                summary_sha256=hashlib.sha256(pack.encode(summary)).hexdigest(),
                tokenizer=public.TOKENIZER, units=public.UNITS, seed=SEED, epochs=EPOCHS,
                batch_size=BATCH, lr=LR, layers=LAYERS, train_projection=True, bf16=True,
                augment=True, shift=True, optimizer="AdamW", objective="joint_loss",
                tal_clips=TAL, conversation_clips=SONI, quota=QUOTA, steps=STEPS,
                schedules={a: hashlib.sha256(pack.encode(list(schedule(a)))).hexdigest() for a in ARMS})


def verified_pack():
    folder, plan = Path("conversation"), Path("plan.json")
    if folder.is_symlink() or plan.is_symlink():
        raise ValueError("Linked public inputs")
    sessions = pack.read_plan(ft.public_path(plan))["sessions"]
    summary = pack.verify(ft.public_path(folder), sessions, SONI)
    if (summary["plan_sha256"], summary["clips"], summary["speakers"]) != (pack.PLAN, SONI, 1):
        raise ValueError("Unexpected conversation pack")
    return summary


def training_rows(model, summary):
    """Read the two pinned training directories only. Never use held references here."""
    groups, texts, hashes, speakers = [], set(), set(), set()
    for folder, count, expected in ((public.checked_folder("train"), TAL, paired.TRAIN),
                                    (Path("conversation"), SONI, summary["dataset_sha256"])):
        rows, digest = ft.dataset(SimpleNamespace(data=folder, limit=None), model)
        if digest != expected or len(rows) != count:
            raise ValueError("Wrong public training cohort")
        labels = json.loads((folder / "manifest.json").read_bytes())
        normalized = {pack.normalize(item["reference"]) for item in labels}
        if "" in normalized or texts & normalized:
            raise ValueError("Overlapping training references")
        texts.update(normalized)
        for (_, path, sha, _), label in zip(rows, labels, strict=True):
            if sha in hashes or path.stem != label["id"]:
                raise ValueError("Repeated or misaligned training video")
            hashes.add(sha)
            if folder.name == "train":
                speakers.add(paired.speaker(path.stem))
            elif not re.fullmatch(r"train_[0-9]{5}", path.stem) or path.stem == "train_01446":
                raise ValueError("Expected a training-only SoniSpeech cue")
        groups.append(sorted(rows, key=lambda r: r[0]))
    if len(speakers) != 58:
        raise ValueError("Wrong TaL training speakers")
    return groups, SimpleNamespace(speakers=speakers, texts=texts, hashes=hashes)


def prior_reader():
    from avsr import ROOT, Recognizer
    base, prior = Path("base.pth"), Path("prior.pt")
    spm = ROOT / "spm/unigram"
    for path, digest in ((base, paired.BASE), (spm / "unigram5000.model", public.TOKENIZER),
                         (spm / "unigram5000_units.txt", public.UNITS)):
        if path.is_symlink() or paired.digest(ft.public_path(path)) != digest:
            raise ValueError("Unexpected public base or tokenizer")
    if prior.is_symlink():
        raise ValueError("Linked prior")
    os.environ["LIPSYNC_MODEL"] = str(base.resolve())
    model = Recognizer(training=True)
    model.video.cuda()
    params = ft.configure(model.video, SimpleNamespace(layers=LAYERS, train_projection=True))
    ft.initialize_public(params, prior, paired.PUBLIC_PRIOR, paired.BASE)
    model.video.eval().requires_grad_(False)
    return model, params


def write(name, value):
    path = OUT / name
    if path.exists() or path.is_symlink():
        raise FileExistsError(path)
    with ft.atomic_writer(path) as out:
        if path.suffix == ".pt":
            torch.save(value, out)
        else:
            out.write(pack.encode(value))


def metadata(arm, recipe):
    if arm not in ARMS:
        raise ValueError("Unknown checkpoint")
    return dict(recipe=recipe, arm=arm, complete=True, updates=STEPS,
                presentations=EPOCHS*(TAL+QUOTA), quota_source="tal" if arm == "control" else "conversation")


def fit_report(recipe):
    ft.public_path(OUT)
    path = OUT / "fit.json"
    if OUT.is_symlink() or path.is_symlink() or not path.is_file():
        raise ValueError("Missing or linked fit report")
    report = json.loads(path.read_bytes())
    if (report["recipe"] != recipe or set(report["packets"]) != set(ARMS)
            or len(set(report["packets"].values())) != len(ARMS)):
        raise ValueError("Wrong training configuration")
    for arm in ARMS:
        if paired.digest(OUT / (arm + ".pt")) != report["packets"][arm]:
            raise ValueError("Changed conversation checkpoint")
    return report


def restore(video, params, arm, report):
    """Allow only an entire finite set of the 12 encoder blocks and projection."""
    required = metadata(arm, report["recipe"])
    path = OUT / (arm + ".pt")
    if path.is_symlink():
        raise ValueError("Linked conversation checkpoint")
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != report["packets"][arm]:
            raise ValueError("Changed conversation checkpoint")
        stream.seek(0)
        packet = torch.load(stream, map_location="cpu", weights_only=True)
    if not isinstance(packet, dict) or set(packet) != {*required, "weights"}:
        raise ValueError("Incomplete conversation packet")
    weights = packet.pop("weights")
    if (packet != required or not isinstance(weights, dict) or set(weights) != set(params)
            or any(not isinstance(x, torch.Tensor) or x.dtype != torch.float32 for x in weights.values())):
        raise ValueError("Incompatible conversation packet")
    public.apply_updates(video, weights)


def load_reader(arm):
    """Return a fresh frozen CUDA Recognizer. All inputs are verified in /work."""
    if arm not in ("prior", *ARMS):
        raise ValueError("Unknown study reader")
    summary = verified_pack()
    report = fit_report(configuration(summary))
    model, params = prior_reader()
    training_rows(model, summary)
    if arm != "prior":
        restore(model.video, params, arm, report)
    return model


@torch.no_grad()
def cache(video, rows):
    records = []
    with continuation.training_precision(), torch.autocast("cuda", dtype=torch.bfloat16):
        for start in range(0, len(rows), BATCH):
            chunk = rows[start:start+BATCH]
            clean = ft.frontend(video, chunk, "cuda")
            flip = ft.frontend(video, chunk, "cuda", mirror=True, shift=True)
            for i, (n, _, _, y) in enumerate(chunk):
                records.append((clean[i, :n].clone(), y.cuda(), flip[i, :n].clone()))
    return records


def fit(video, params, groups, arm):
    primary, more = groups
    quota = primary if arm == "control" else more
    torch.manual_seed(SEED)
    optimizer = torch.optim.AdamW(params.values(), lr=LR, fused=True)
    start = time.monotonic()
    updates, totals = 0, Counter()
    with continuation.training_precision():
        for epoch, slots in enumerate(schedule(arm), 1):
            counts, loss_sum = Counter(), 0.
            for offset in range(0, len(slots), BATCH):
                batch = []
                for extra, i, seed in slots[offset:offset+BATCH]:
                    record = (quota if extra else primary)[i]
                    x, y = ft.augmented_record(record, random.Random(seed))
                    batch.append((x, y))
                    counts.update(clips=1, frames=len(x), tokens=len(y))
                    if extra:
                        counts.update(quota_clips=1, quota_frames=len(x), quota_tokens=len(y))
                optimizer.zero_grad(set_to_none=True)
                with torch.autocast("cuda", dtype=torch.bfloat16):
                    loss = ft.joint_loss(video, batch)
                loss.backward()
                torch.nn.utils.clip_grad_norm_(params.values(), 1., error_if_nonfinite=True)
                optimizer.step()
                updates += 1
                loss_sum += loss.item()*len(batch)
            if counts["clips"] != TAL+QUOTA or counts["quota_clips"] != QUOTA:
                raise ValueError("Incomplete epoch")
            totals.update(counts)
            public.log("epoch", arm=arm, epoch=epoch, updates=updates, **counts,
                       loss=loss_sum/counts["clips"], seconds=round(time.monotonic()-start, 2))
    optimizer.zero_grad(set_to_none=True)
    if updates != STEPS:
        raise ValueError("Incomplete optimizer schedule")
    return dict(totals, updates=updates)


def train(model, initial, groups, recipe):
    # Eval uses a separate FP32 model. ESPnet casts positional caches in
    # place under mixed precision, and both arms start at the identical prior.
    video = deepcopy(model.video)
    params = ft.configure(video, SimpleNamespace(layers=LAYERS, train_projection=True))
    if set(params) != set(initial):
        raise ValueError("Wrong trainable parameters")
    records = [cache(video, rows) for rows in groups]
    packets, stats = {}, {}
    for arm in ARMS:
        video.load_state_dict(initial, strict=False)
        stats[arm] = fit(video, params, records, arm)
        path = arm + ".pt"
        write(path, dict(metadata(arm, recipe), weights={k: p.detach().cpu() for k, p in params.items()}))
        packets[arm] = paired.digest(OUT / path)
        public.log("checkpoint", arm=arm, sha256=packets[arm], **stats[arm])
    write("fit.json", dict(recipe=recipe, packets=packets, stats=stats))


def check_split(data, reserved):
    """Check disjointness AFTER both fits, before any regression predictions."""
    people = set(data.groups)
    texts = {pack.normalize(value) for value in data.refs}
    hashes = {bytes.fromhex(paired.digest(Path(data.split) / (key + ".gray"))) for key in data.ids}
    if people & reserved.speakers or texts & reserved.texts or hashes & reserved.hashes:
        raise ValueError("TaL evaluation speaker, phrase or video overlap")
    reserved.speakers.update(people)
    reserved.texts.update(texts)
    reserved.hashes.update(hashes)


@torch.inference_mode()
def regressions(model, params, report, reserved):
    data = [continuation.evaluation_set(model, split) for split in ("dev", "test")]
    for cohort in data:
        check_split(cohort, reserved)
    scores, errors = {}, {}
    for arm in ("prior", *ARMS):
        if arm != "prior":
            restore(model.video, params, arm, report)
        for cohort in data:
            split = cohort.split
            outputs = beam.predict(model, cohort.inputs, paired.WIDTH)
            result, costs = paired.metrics(cohort.refs, outputs)
            if arm == "prior" and (result["errors"], result["exact"]) != {
                    "dev": (435, 5), "test": (560, 0)}[split]:
                raise ValueError("Mixed baseline not reproduced")
            scores.setdefault(split, {})[arm] = result
            errors.setdefault(split, {})[arm] = costs
            public.log("score", arm=arm, split=split, **result)
    results = dict(recipe=report["recipe"], packets=report["packets"], beam=paired.WIDTH,
                   decoder="attention_ctc", bootstrap_draws=paired.DRAWS, selection=False)
    for cohort in data:
        split = cohort.split
        pairs = {a + "_vs_" + b: continuation.compare(cohort, errors[split][b], errors[split][a])
                 for a, b in (("control", "prior"), ("treatment", "prior"), ("treatment", "control"))}
        results[split] = dict(dataset_sha256=paired.SPLIT if split == "dev" else public.TEST,
                              speakers=len(set(cohort.groups)), scores=scores[split], comparisons=pairs)
        public.log("paired", split=split, **pairs)
    write("tal.json", results)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--public-data-only", action="store_true", required=True)
    parser.parse_args()
    os.umask(0o077)
    if not torch.cuda.is_available() or not torch.cuda.is_bf16_supported():
        parser.error("Training requires BF16 CUDA")
    if OUT.is_symlink() or ft.public_path(OUT).exists():
        parser.error("Start in a fresh public workspace without conversation-study/")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    summary = verified_pack()
    recipe = configuration(summary)
    model, params = prior_reader()
    groups, reserved = training_rows(model, summary)
    OUT.mkdir(mode=0o700)
    public.log("ready", **recipe)
    train(model, params, groups, recipe)
    report = fit_report(recipe)
    regressions(model, params, report, reserved)
    public.log("done", packets=report["packets"])


if __name__ == "__main__":
    main()
