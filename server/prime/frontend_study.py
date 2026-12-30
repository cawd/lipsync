"""Fine-tune the visual front end directly on public silent videos.

From an isolated GPU workspace containing base.pth, prior.pt and the pinned
TaL train/dev/test directories: python prime/frontend_study.py --public-data-only
This experiment never exports weights into the installed reader.
"""
import argparse
import json
import os
from pathlib import Path
import random
import time
from types import SimpleNamespace

import torch
import torch.nn.functional as F
from torch.nn.utils.rnn import pad_sequence

if __package__:
    from . import paired_report as paired
    from .export_tuned import apply_updates, load_updates
    from .view_study import TEST
else:
    import paired_report as paired
    from export_tuned import apply_updates, load_updates
    from view_study import TEST

beam = paired.beam
ft = beam.ev.ft
ARMS = ("projection", "pixels", "camera")
EPOCHS = 3
BATCH = 6


def prepare(video, arm):
    if arm not in ARMS:
        raise ValueError("Unknown study arm")
    # Preserve stock normalization buffers, including on variable-length padding.
    video.eval().requires_grad_(False)
    video.proj_encoder.requires_grad_(True)
    if arm != "projection":
        video.frontend.requires_grad_(True)
    return {k: v for k, v in video.named_parameters() if v.requires_grad}


def augment(x, rng, camera):
    # All frames of a hold see the same geometry and lighting. No synthetic
    # motion. Normalize before temporal padding, exactly as in ft.frontend.
    x = (x.float() / 255 - .421) / .165
    if rng.random() < .5:
        x = x.flip(-1)
    y, z = rng.randrange(7), rng.randrange(7)
    x = F.pad(x, (3, 3, 3, 3), mode="replicate")[:, :, y:y+88, z:z+88]
    if camera:
        size = rng.randint(76, 100)
        x = F.interpolate(x, (size, size), mode="bilinear", align_corners=False)
        first = (88-size)//2
        x = F.pad(x, (first, 88-size-first)*2, mode="replicate")
        x = (x*rng.uniform(.80, 1.2) + rng.uniform(-.5, .5)).clamp(-.421/.165, .579/.165)
    return x


def log(event, **data):
    print(json.dumps(dict(event=event, **data)), flush=True)


def train(model, rows, arm):
    video = model.video
    params = prepare(video, arm)
    torch.manual_seed(42)
    order = random.Random(42)
    optimizer = torch.optim.AdamW(params.values(), lr=4e-6, fused=True)
    start = time.monotonic()
    for epoch in range(1, EPOCHS+1):
        # Same length buckets and example order across arms. Independently
        # seed every sample so camera draws cannot affect future mirrors.
        groups = [rows[i:i+BATCH] for i in range(0, len(rows), BATCH)]
        order.shuffle(groups)
        total = count = 0
        for step, group in enumerate(groups, 1):
            rng = random.Random(1000*epoch+step)
            frames = [augment(x, random.Random(rng.getrandbits(64)), arm == "camera") for x, _ in group]
            optimizer.zero_grad(set_to_none=True)
            with torch.autocast("cuda", dtype=torch.bfloat16):
                encoded = video.frontend(pad_sequence(frames, batch_first=True))
                batch = [(out[:len(x)], label) for out, (x, label) in zip(encoded, group, strict=True)]
                loss = ft.joint_loss(video, batch)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(params.values(), 1., error_if_nonfinite=True)
            optimizer.step()
            count += len(group)
            total += float(loss.detach()) * len(group)
            if step % 20 == 0 or count == len(rows):
                log("train", arm=arm, epoch=epoch, processed=count, mean_loss=total/count,
                    seconds=round(time.monotonic()-start, 2))
    with ft.atomic_writer(Path(arm+".pt")) as f:
        torch.save(dict(prior=paired.PUBLIC_PRIOR, train=paired.TRAIN, epoch=EPOCHS,
                        arm=arm, weights={k: p.detach().cpu() for k, p in params.items()}), f)


@torch.inference_mode()
def measure(model, arm, split="dev"):
    # A cache computed before a frontend change would silently score old features.
    folder = Path(split)
    args = SimpleNamespace(data=folder, device="cuda", batch_size=BATCH, limit=None)
    batches, sha = beam.ev.cache_data(args, model)
    if sha != {"dev": paired.SPLIT, "test": TEST}[split]:
        raise ValueError("Unrecognized public split")
    manifest = json.loads((folder/"manifest.json").read_text())
    manifest.sort(key=lambda r: (folder/(r["id"]+".gray")).stat().st_size)
    refs = [x for _, labels in batches for x in labels]
    if refs != [r["reference"] for r in manifest]:
        raise ValueError("Video and label order disagree")
    answers = beam.predict(model, batches, 6)
    scores, errors = paired.metrics(refs, answers)
    if split == "dev":
        output = [dict(id=r["id"], text=h[0]) for r, h in zip(manifest, answers, strict=True)]
        Path(arm+".pred").write_text(json.dumps(output))
    log("score", arm=arm, split=split, digest=sha, **scores)
    return scores, errors, [paired.speaker(r["id"]) for r in manifest], [len(beam.ev.words(r)) for r in refs]


def choose(scores):
    if set(scores) != {"prior", *ARMS} or any(
            s["clips"] != 97 or s["words"] != 761 for s in scores.values()):
        raise ValueError("Incomplete experiment")
    prior = scores["prior"]
    if (prior["errors"], prior["exact"]) != (435, 5):
        raise ValueError("Baseline not reproduced")
    eligible = [a for a in ARMS if scores[a]["errors"] < prior["errors"]
                and scores[a]["exact"] >= prior["exact"]]
    return min(eligible, key=lambda a: (scores[a]["errors"], -scores[a]["exact"], a), default=None)


def restore(video, path, arm):
    packet = torch.load(path, map_location="cpu", weights_only=True)
    if (packet["prior"], packet["train"], packet["arm"], packet["epoch"]) != (
            paired.PUBLIC_PRIOR, paired.TRAIN, arm, EPOCHS):
        raise ValueError("Wrong study packet")
    params = prepare(video, arm)
    weights = packet["weights"]
    if set(params) != set(weights) or any(
            v.shape != params[k].shape or v.dtype != torch.float32 or not v.isfinite().all()
            for k, v in weights.items()):
        raise ValueError("Mismatched front end")
    video.load_state_dict(weights, strict=False)


def main():
    from avsr import Recognizer
    torch.set_num_threads(1)
    base, source = Path("base.pth"), Path("prior.pt")
    if paired.digest(source) != paired.PUBLIC_PRIOR:
        raise ValueError("Wrong starting model")
    os.environ["LIPSYNC_MODEL"] = str(base)
    model = Recognizer(training=True)
    apply_updates(model.video, load_updates(source, base))
    video = model.video.eval().cuda()
    initial = {k: p.detach().clone() for k, p in prepare(video, "pixels").items()}
    data, sha = ft.dataset(SimpleNamespace(data=Path("train"), limit=None), model)
    if sha != paired.TRAIN or len(data) != 555:
        raise ValueError("Expected frozen public train set")
    rows = []
    for n, path, fingerprint, label in sorted(data, key=lambda r: r[0]):
        raw = path.read_bytes()
        if ft.hashlib.sha256(raw).digest() != fingerprint:
            raise ValueError("Clip changed")
        rows.append((torch.frombuffer(bytearray(raw), dtype=torch.uint8).view(n, 1, 88, 88).cuda(), label.cuda()))
    scores, errors = {}, {}
    for arm in ("prior", *ARMS):
        video.load_state_dict(initial, strict=False)
        if arm != "prior":
            train(model, rows, arm)
        scores[arm], errors[arm], groups, words = measure(model, arm)
        if arm == "prior" and (scores[arm]["errors"], scores[arm]["exact"]) != (435, 5):
            raise ValueError("Baseline not reproduced")
    comparisons = {}
    for arm in ARMS:
        for control in ("prior", "projection"):
            if arm != control:
                comparisons[arm+"_vs_"+control] = paired.compare(groups, words, errors[control], errors[arm])
    winner = choose(scores)
    report = dict(scores=scores, comparisons=comparisons, winner=winner, prior=paired.PUBLIC_PRIOR,
                  sha256=paired.digest(Path(winner+".pt")) if winner else None)
    with Path("decision.json").open("x") as out:
        json.dump(report, out)
    log("selection", winner=winner)
    if winner:
        video.load_state_dict(initial, strict=False)
        restore(video, Path(winner+".pt"), winner)
        measure(model, winner, "test")
    log("done")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.parse_args()
    os.umask(0o077)
    main()
