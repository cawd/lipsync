"""Offline small-batch and projection interpolation experiments on Mac CPU.

Pass --lighting the output folder of the previous lighting experiment. The
recipes are fixed before reading any scores. They all use the same 18 training
slots and first 14 historical videos. No held-out or recent example is fitted.
Every output goes to a new private temporary directory.
"""
import argparse
import copy
import hashlib
import json
import os
import random
import tempfile
import time
from pathlib import Path

import torch

from light_study import Frontend, ROOT, TEST_LIGHTS, save, snapshot, verified_adapter
from samples import FRAME_BYTES
from train import _fits_ctc, _phrase_key, joint_loss

PLANS = {
    "blend": dict(start="blend", batch=0, rate=0., epochs=0),
    "pairs": dict(start="stock", batch=2, rate=.002, epochs=4),
    "four": dict(start="stock", batch=4, rate=.003, epochs=4),
    "refine": dict(start="blend", batch=4, rate=.00025, epochs=2),
}


def validate_split(training, reserved, recent):
    groups = (training, reserved, recent)
    if list(map(len, groups)) != [32, 6, 2]:
        raise ValueError("Require the exact original 32, six reserved and two recent recordings.")
    seen, words = set(), set()
    for rows in groups:
        clips = {v for _, v in rows}
        keys = {_phrase_key(t) for t, _ in rows}
        if len(clips) != len(rows) or "" in keys or seen & clips or words & keys:
            raise ValueError("Duplicate video or overlapping label across evaluation groups.")
        seen.update(clips)
        words.update(keys)


@torch.no_grad()
def blend(first, second, *others):
    """Average updates in weight space, removing LoRA factor basis ambiguity.

    Reducing a small core via SVD yields the best rank-8 approximation of
    the mean delta. Split the singular values evenly between the two factors
    for stable further optimization. Never average unrelated LoRA factors.
    """
    rank = first.down.out_features
    sources = (first, second, *others)
    left = torch.cat([a.up.weight.double() for a in sources], dim=1)
    right = torch.cat([a.down.weight.double().T for a in sources], dim=1)
    u, r = torch.linalg.qr(left, mode="reduced")
    v, s = torch.linalg.qr(right, mode="reduced")
    a, sigma, b = torch.linalg.svd((r / len(sources)) @ s.T, full_matrices=False)
    scale = sigma[:rank].sqrt()
    result = copy.deepcopy(first)
    result.up.weight.copy_((u @ a[:, :rank]) * scale)
    result.down.weight.copy_(scale[:, None] * (b[:rank, :] @ v.T))
    return result


def update(adapter, optimizer, records, loss_fn):
    """Unpadded examples with mean gradient and a single norm clip per update."""
    optimizer.zero_grad(set_to_none=True)
    for sample in records:
        (loss_fn(sample) / len(records)).backward()
    torch.nn.utils.clip_grad_norm_(adapter.parameters(), 1., error_if_nonfinite=True)
    optimizer.step()


def fit(model, records, seed_adapter, *, start, batch, rate, epochs):
    from avsr import ProjectionAdapter
    torch.manual_seed(42)
    shuffle = random.Random(42)
    adapter = (copy.deepcopy(seed_adapter) if start == "blend"
               else ProjectionAdapter(model.video.proj_encoder))
    if not epochs:
        return adapter.eval()
    optimizer = torch.optim.AdamW(adapter.parameters(), lr=rate)
    items = records.copy()

    def loss(sample):
        labels, f = sample
        return joint_loss(model.video, model.encode(f, adapter), labels)

    for _ in range(epochs):
        shuffle.shuffle(items)
        for i in range(0, len(items), batch):
            update(adapter, optimizer, items[i:i+batch], loss)
    return adapter.eval()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def stage(model, adapter, folder):
    from mac_adapter import export_projection
    directory = folder / "candidate"
    directory.mkdir(mode=0o700, parents=True)
    torch.save({"base_id": model.base_id, "weights": adapter.state_dict()}, directory / "adapter.pt")
    previous = os.environ["LIPSYNC_DATA"]
    try:
        os.environ["LIPSYNC_DATA"] = str(folder)
        export_projection("candidate", folder / "projection.bin")
    finally:
        os.environ["LIPSYNC_DATA"] = previous
    verified_adapter(model, folder, directory)
    return {p: digest(folder / p) for p in ("projection.bin", "candidate/adapter.pt")}


def evaluate(cache, adapter, reserved, recent, name):
    validation = cache.score(adapter, reserved, ["ambient"])
    fresh = cache.score(adapter, recent, ["ambient"])
    print(json.dumps(dict(model=name, validation_errors=validation["ambient"]["errors"],
                          recent_errors=fresh["ambient"]["errors"])), flush=True)
    validation.update(cache.score(adapter, reserved, TEST_LIGHTS[1:]))
    print(json.dumps(dict(model=name, validation={k: v["errors"] for k, v in validation.items()},
                          recent=fresh["ambient"])), flush=True)
    return dict(validation=validation, recent=fresh)


def pool(cache, directory, reserved, recent, active, lighting, report):
    # Fixed equal weights across independent fits. Exclude the "blend" and
    # "refine" outputs because both already include active and lighting.
    sources = [active, lighting]
    for name in ("pairs", "four"):
        folder = directory / name
        if digest(folder / "projection.bin") != report["results"][name]["sha256"]["projection.bin"]:
            raise ValueError("Staged trial changed.")
        sources.append(verified_adapter(cache.model, folder, folder / "candidate"))
    adapter = blend(*sources)
    folder = directory / "pool"
    files = stage(cache.model, adapter, folder)
    print("Staged", folder / "projection.bin", flush=True)
    result = evaluate(cache, adapter, reserved, recent, "pool")
    result["sha256"] = files
    report["plans"]["pool"] = dict(equal_weight=["active", "lighting", "pairs", "four"])
    report["results"]["pool"] = result
    save(folder, dict(**result, plan=report["plans"]["pool"]))
    save(directory, report)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lighting", type=Path, required=True)
    args = parser.parse_args()
    os.umask(0o077)
    torch.set_num_threads(2)
    torch.set_num_interop_threads(1)
    os.environ["LIPSYNC_DATA"] = str(ROOT)
    os.environ["LIPSYNC_MODEL"] = str(Path(__file__).resolve().parent / "models/vsr_trlrs2lrs3vox2avsp_base.pth")
    from avsr import Recognizer
    model = Recognizer(training=True)
    (base, reserved, _, _, recent), feedback = snapshot()
    training = base + feedback
    validate_split(training, reserved, recent)
    active = verified_adapter(model, ROOT, ROOT / "parker")
    lighting = verified_adapter(model, args.lighting, args.lighting / "candidate")
    initial = blend(active, lighting)
    cache = Frontend(model)
    directory = Path(tempfile.mkdtemp(prefix="lipsync-batches-"))
    print("Private study", directory, flush=True)
    report = dict(version=1, threads=2, seed=42, plans=PLANS.copy(), base_id=model.base_id,
                  active_sha256=digest(ROOT/"projection.bin"), lighting_sha256=digest(args.lighting/"projection.bin"),
                  counts=dict(calibration=len(base), feedback=len(feedback), reserved=len(reserved), recent=len(recent)),
                  results={})
    records = []
    for name, plan in PLANS.items():
        start = time.perf_counter()
        if plan["epochs"] and not records:
            for t, v in training:
                labels = model.labels(t)
                if not _fits_ctc(labels, len(v) // FRAME_BYTES):
                    raise ValueError("Unalignable training sample.")
                records.append((labels, cache.features(v, "ambient")))
        adapter = fit(model, records, initial, **plan)
        folder = directory / name
        files = stage(model, adapter, folder)
        print("Staged", folder / "projection.bin", flush=True)
        result = evaluate(cache, adapter, reserved, recent, name)
        result.update(sha256=files, seconds=round(time.perf_counter()-start, 1))
        report["results"][name] = result
        save(folder, dict(**result, plan=plan))
        save(directory, report)
    report["results"]["active"] = evaluate(cache, active, reserved, recent, "active")
    save(directory, report)
    pool(cache, directory, reserved, recent, active, lighting, report)


if __name__ == "__main__":
    main()
