"""Offline brightness and contrast study for the Mac projection.

Run .venv/bin/python light_study.py --prior /path/to/adapter-backup from server/.
Both adapter.pt and projection.bin must be in the backup. This replays the
original 14-correction cohort, then scores newer disjoint clips separately.
Outputs go to a private temporary folder. Nothing is installed.

Each perturbed clip repeats the original phrase. Treat the lighting variants
as stress tests, not additional independent recordings or new sessions.
"""
import argparse
import hashlib
import json
import os
import random
import tempfile
from pathlib import Path

import numpy as np
import torch

from corrections import training_samples
from samples import FRAME_BYTES, atomic_writer, load_samples, validate_frames
from train import _fits_ctc, _phrase_key, joint_loss, split
from transfer_study import aggregate

# sRGB-domain tone curves applied consistently to every frame of a clip.
# Parameters are gamma, gain, contrast, black offset and lateral light slope.
LIGHTS = {
    "ambient": (1., 1., 1., 0., 0.),
    "dim": (1.24, .85, 1., 3., 0.),
    "bright": (.81, 1.13, 1., 0., 0.),
    "haze": (1., 1., .68, 12., 0.),
    "side": (1.05, .95, .95, 0., .30),
    "train_dim": (1.17, .90, .96, 2., 0.),
    "train_bright": (.88, 1.08, .90, 5., 0.),
    "train_flat": (.97, 1., .77, 3., -.10),
}
TEST_LIGHTS = ("ambient", "dim", "bright", "haze", "side")
TRAIN_LIGHTS = ("ambient", "train_dim", "train_bright", "train_flat")
ROOT = Path.home() / "Library/Application Support/LipSync/Learning"


def relight(video, name):
    validate_frames(video)
    if name == "ambient":
        return video
    gamma, gain, contrast, black, slope = LIGHTS[name]
    # A 256 x 88 lookup table keeps tone mapping deterministic and inexpensive.
    level = np.arange(256, dtype=np.float32)[:, None] / 255
    x = np.linspace(-1, 1, 88, dtype=np.float32)
    pixels = 255 * level ** gamma * gain * (1 + x * slope)
    lut = np.rint((pixels - 128) * contrast + 128 + black).clip(0, 255).astype(np.uint8)
    image = np.frombuffer(video, dtype=np.uint8).reshape(-1, 88)
    return lut[image, np.arange(88)].tobytes()


def datasets(calibration, feedback, recent):
    base, reserved = split(calibration)
    videos = {v for _, v in calibration}
    phrases = {_phrase_key(t) for t, _ in calibration}
    if len(videos) != 24 or len(phrases) != 24 or "" in phrases:
        raise ValueError("Require 24 distinct calibration labels and videos.")
    # Keep recent examples disjoint from both cohorts by normalized transcript
    # and exact video. Exclude overlaps rather than training on a recent clip.
    old = []
    for t, v in feedback:
        if v in videos or not _phrase_key(t) or _phrase_key(t) in phrases:
            continue
        videos.add(v)
        old.append((t, v))
    phrases.update(_phrase_key(t) for t, _ in feedback)
    videos.update(v for _, v in feedback)
    blind = []
    for t, v in recent:
        if v not in videos and _phrase_key(t) and _phrase_key(t) not in phrases:
            blind.append((t, v))
            videos.add(v)
    # Deterministic development split by normalized phrase, not individual clip.
    unique = list(dict.fromkeys(_phrase_key(t) for t, _ in old))
    if len(unique) < 6:
        raise ValueError("Too few independent training phrases.")
    dev_keys = set(unique[1::3])
    dev = [(t, v) for t, v in old if _phrase_key(t) in dev_keys]
    train = [(t, v) for t, v in old if _phrase_key(t) not in dev_keys]
    return base, reserved, train, dev, blind


def snapshot():
    calibration = load_samples("parker")
    feedback = training_samples("parker")
    if len(feedback) < 14 or sum(len(v) for _, v in feedback[:14]) != 1266 * FRAME_BYTES:
        raise ValueError("The original 14-video cohort is no longer present in order.")
    recent = feedback[14:] + training_samples("parker", kind="confirmed")
    data = datasets(calibration, feedback[:14], recent)
    eligible = set(data[2] + data[3])
    # Preserve the order of the first 14 archived videos for the final refit.
    # Never reopen the mutable database after starting a trial.
    original = [row for row in reversed(feedback[:14]) if row in eligible]
    return data, original


class Frontend:
    def __init__(self, model):
        self.model = model
        self.cache = {}

    def features(self, video, light):
        key = video, light
        if key not in self.cache:
            self.cache[key] = self.model.features(relight(video, light))
        return self.cache[key]

    def score(self, adapter, rows, lights):
        return {light: aggregate(self.model, [(t, self.features(v, light)) for t, v in rows], adapter)
                for light in lights} if rows else {}


def read_adapter(model, folder):
    from avsr import ProjectionAdapter
    packet = torch.load(folder / "adapter.pt", map_location="cpu", weights_only=True)
    if packet["base_id"] != model.base_id:
        raise ValueError("Incompatible adapter.")
    adapter = ProjectionAdapter(model.video.proj_encoder)
    adapter.load_state_dict(packet["weights"])
    return adapter.eval()


def setup():
    os.umask(0o077)
    torch.set_num_threads(3)
    torch.set_num_interop_threads(1)
    os.environ["LIPSYNC_DATA"] = str(ROOT)
    os.environ["LIPSYNC_MODEL"] = str(Path(__file__).resolve().parent / "models/vsr_trlrs2lrs3vox2avsp_base.pth")
    from avsr import Recognizer
    return Recognizer(training=True)


def summarize(stage, name, scores):
    print(json.dumps(dict(stage=stage, model=name, errors={k: v["errors"] for k, v in scores.items()},
                          words=sum(v["words"] for v in scores.values()))), flush=True)


# One frontend pass per (clip, condition), shared across all fits. Interleave
# lighting by clip and epoch so batches do not all end with the same exposure.
PLANS = {
    "balanced": (.0015, ("ambient", "train_dim", "ambient", "train_bright")),
    "varied": (.0015, TRAIN_LIGHTS),
    "gentle": (.001, ("ambient", "train_dim", "ambient", "train_bright")),
}


def fit(cache, rows, plan):
    from avsr import ProjectionAdapter
    model = cache.model
    rate, schedule = PLANS[plan]
    torch.manual_seed(42)
    shuffle = random.Random(42)
    adapter = ProjectionAdapter(model.video.proj_encoder)
    optimizer = torch.optim.AdamW(adapter.parameters(), lr=rate)
    batches = []
    for i, (t, video) in enumerate(rows):
        labels = model.labels(t)
        if _fits_ctc(labels, len(video) // FRAME_BYTES):
            batches.append((i, labels, video))
    for epoch in range(len(schedule)):
        shuffle.shuffle(batches)
        for index, labels, video in batches:
            light = schedule[(epoch + index) % len(schedule)]
            features = cache.features(video, light)
            optimizer.zero_grad(set_to_none=True)
            loss = joint_loss(model.video, model.encode(features, adapter), labels)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(adapter.parameters(), 1, error_if_nonfinite=True)
            optimizer.step()
    return adapter.eval()


def rank(scores):
    # Original and the mean over relit variants carry equal weight.
    changed = [v["phrase_wer"] for light, v in scores.items() if light != "ambient"]
    original = scores["ambient"]["phrase_wer"]
    return (original + sum(changed) / len(changed), original)


def trial(cache, data, original, folder):
    from mac_adapter import export_projection
    base, reserved, train, dev, blind = data
    development = {}
    for plan in PLANS:
        adapter = fit(cache, base + train[::-1], plan)
        development[plan] = cache.score(adapter, dev, TEST_LIGHTS)
        summarize("development", plan, development[plan])
    selected = min(development, key=lambda name: rank(development[name]))
    print(json.dumps(dict(selected=selected)), flush=True)
    # The choice is locked before scoring the six or fresh feedback. Refit
    # from stock using every eligible historical clip in the original order.
    if len(original) != len(train + dev) or set(original) != set(train + dev):
        raise ValueError("Inconsistent training cohort.")
    chosen = fit(cache, base + original, selected)
    (folder / "candidate").mkdir()
    torch.save(dict(base_id=cache.model.base_id, weights=chosen.state_dict()), folder / "candidate/adapter.pt")
    old_data = os.environ["LIPSYNC_DATA"]
    try:
        os.environ["LIPSYNC_DATA"] = str(folder)
        export_projection("candidate", folder / "projection.bin")
    finally:
        os.environ["LIPSYNC_DATA"] = old_data
    print("Private candidate", folder / "projection.bin", flush=True)
    validation = cache.score(chosen, reserved, TEST_LIGHTS)
    fresh = cache.score(chosen, blind, ["ambient"])
    summarize("validation", "candidate", validation)
    summarize("blind", "candidate", fresh)
    return dict(version=1, seed=42, threads=3, selected=selected, plans=PLANS,
                transforms=LIGHTS, development=development,
                counts=dict(base=len(base), feedback=len(original), dev=len(dev), blind=len(blind)),
                candidate=dict(validation=validation, blind=fresh),
                sha256={f: hashlib.sha256((folder / f).read_bytes()).hexdigest()
                        for f in ("candidate/adapter.pt", "projection.bin")})


def save(folder, report):
    with atomic_writer(folder / "report.json") as f:
        f.write((json.dumps(report, sort_keys=True, indent=2) + "\n").encode())


def verified_adapter(model, folder, weights):
    adapter = read_adapter(model, weights)
    matrix = model.video.proj_encoder.weight + adapter.up.weight.detach() @ adapter.down.weight.detach()
    if (folder / "projection.bin").read_bytes()[72:] != matrix.half().numpy().tobytes():
        raise ValueError("Projection differs from the corresponding adapter.")
    return adapter


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prior", type=Path, required=True,
                        help="Backup directory with adapter.pt and projection.bin.")
    args = parser.parse_args()
    model = setup()
    data, original = snapshot()
    cache = Frontend(model)
    references = {"active": verified_adapter(model, ROOT, ROOT / "parker"),
                  "prior": verified_adapter(model, args.prior, args.prior)}
    folder = Path(tempfile.mkdtemp(prefix="lipsync-light-"))
    report = trial(cache, data, original, folder)
    for name, adapter in references.items():
        report[name] = dict(validation=cache.score(adapter, data[1], TEST_LIGHTS),
                            blind=cache.score(adapter, data[4], ["ambient"]))
        for group, results in report[name].items():
            summarize(group, name, results)
    save(folder, report)


if __name__ == "__main__":
    main()
