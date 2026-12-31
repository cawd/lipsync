"""Offline whole-hold motion experiment on public 25 Hz mouth crops.

    python -B -m server.prime.quiet_motion --public-data-only

The default replays only the fixed TaL80 development swallows, TaL dev
messages and LipType development users. After freezing the rule, add
--historical to check previously studied positives. The negatives are
development controls throughout. Edges are nested in full takes and
closed is a subset of edges. Never pool their counts or trim a message
based on a quiet subwindow. No model, network or file output.
"""
import argparse
from dataclasses import dataclass
from hashlib import sha256
import json
from pathlib import Path

import numpy as np

if __package__:
    from . import open_memory, rest_hold, speaker_split, tal_sessions
else:
    import open_memory, rest_hold, speaker_split, tal_sessions


LAGS = (1, 4)  # 40 and 160 ms. Adjacent pairs cover periodic changes.
RIDGE = .001
LIMIT = .18
MIN_CONTRAST = 4
MIN_FRAMES = 25


@dataclass(frozen=True)
class Motion:
    raw: float  # FrozenMouth baseline in eight-bit luma levels
    peak: float | None  # normalized residual, absent if insufficient evidence

    @property
    def quiet(self):
        return self.peak is not None and self.peak < LIMIT


def residual(before, after):
    """Remove the best small shared translation from each 8×12 difference.

    Inputs include a one-block halo for central differences. The centered
    gradients of the pair midpoint predict how a small translation would
    change the normalized image. Solve the 2×2 normal equations for the
    minimum of mean((d - vx*x - vy*y)^2) + ridge*(vx^2 + vy^2). Keeping the
    penalty in the result makes weak gradients conservative.
    """
    d = after[:, 1:-1, 1:-1] - before[:, 1:-1, 1:-1]
    mid = (before + after) * .5
    x = (mid[:, 1:-1, 2:] - mid[:, 1:-1, :-2]) * .5
    y = (mid[:, 2:, 1:-1] - mid[:, :-2, 1:-1]) * .5
    x -= x.mean((1, 2), keepdims=True)
    y -= y.mean((1, 2), keepdims=True)

    def product(p, q):
        return (p * q).mean((1, 2))

    a, b, c = product(x, x) + RIDGE, product(x, y), product(y, y) + RIDGE
    u, v = product(x, d), product(y, d)
    explained = (c*u*u - 2*b*u*v + a*v*v) / (a*c - b*b)
    return np.sqrt(np.maximum(0, product(d, d) - explained))


def measure(frames):
    """Score one complete hold. A single distinct pose keeps the message."""
    if frames.dtype != np.uint8 or frames.shape[1:] != (88, 88) or not 5 <= len(frames) <= 375:
        raise ValueError("Expected 5–375 grayscale 88×88 frames")
    # 4×4 luma means plus a halo. The inner patch is the same 48×32
    # region as FrozenMouth. That baseline uses 8×8 means against frame 0.
    blocks = frames[:, 24:64, 16:72].reshape(-1, 10, 4, 14, 4).mean((2, 4))
    center = blocks[:, 1:-1, 1:-1]
    coarse = center.reshape(-1, 4, 2, 6, 2).mean((2, 4))
    raw = float((coarse - coarse[:1]).std((1, 2)).max())
    contrast = center.std((1, 2), keepdims=True)
    if len(frames) < MIN_FRAMES or contrast.min() < MIN_CONTRAST:
        return Motion(raw, None)
    normalized = (blocks - center.mean((1, 2), keepdims=True)) / contrast
    peak = max(residual(normalized[:-k], normalized[k:]).max() for k in LAGS)
    return Motion(raw, float(peak))


checked = tal_sessions.checked
require = rest_hold.require


def score(folder, row):
    count = row["frames"] if "frames" in row else row["to_frame"] - row["from_frame"]
    path = folder / (row["id"] + ".gray")
    require(not folder.is_symlink() and not path.is_symlink() and 5 <= count <= 375
            and path.stat().st_size == count * rest_hold.FRAME, "Invalid public crop")
    data = checked(path, row["sha256"])
    return measure(np.frombuffer(data, np.uint8).reshape(count, 88, 88))


def messages(root, historical):
    """Filter on pinned manifests and dev membership before reading pixels."""
    tal = root / "tal"
    checked(tal / "SOURCE.txt", tal_sessions.CREDIT)
    labels = json.loads(checked(tal / "manifest.json", tal_sessions.MANIFEST))
    index = {r["id"]: r for r in json.loads(checked(tal / "inventory.json", tal_sessions.INVENTORY))}
    rows = [dict(r, sha256=index[r["id"]]["sha256"]) for r in labels]
    development = speaker_split.partitions(rows)["dev"]
    subset = [dict(id=r["id"], reference=r["reference"]) for r in development]
    require(sha256(json.dumps(subset).encode()).hexdigest() == rest_hold.DEV, "Changed development set")
    dev = {r["id"] for r in development}

    phone = root / "frontier/liptype"
    checked(phone / "SOURCE.txt", "7f7695a3ceeea8d1dc9bb6c127175dbf2e61c3b3c8bfe1b9c90b253e29509fe5")
    valid = {r["id"] for r in json.loads(checked(phone / "valid.json", open_memory.VALID))}
    tracked = [r for r in json.loads(checked(phone / "inventory.json", open_memory.INVENTORY))
               if r["id"] in valid]
    require(len(tracked) == len(valid) == 866, "Changed phone inventory")
    yield "tal_dev", tal, [index[r["id"]] for r in development]
    yield "phone_dev", phone, [r for r in tracked if r["speaker"] in open_memory.DEVELOPMENT]
    if not historical:
        return
    yield "tal_other", tal, [index[r["id"]] for r in labels if r["id"] not in dev]
    yield "phone_other", phone, [r for r in tracked if r["speaker"] in open_memory.HOLDOUT]

    # SoniSpeech fingerprints from lowshot_advance and session_transfer.
    # Both sets below are from the same speaker. Keep torch out of this audit.
    continued = root / "frontier/conversation-mix/continued"
    checked(continued / "SOURCE.txt", "1b12a90641ed557a6c7152b9fafc21312b6c0eda55813c5470a9f78646fb1275")
    labels = json.loads(checked(continued / "manifest.json",
                               "93214e488c7fc19fc039c0f0d32fd55c25cebe656b8e0c79fcc3494ef301a868"))
    sessions = json.loads(checked(continued / "inventory.json",
                                 "4c8f71d1921c44a09d3e2b1e3ac8026621b3875eb038c5402689ff9f9d3ff571"))
    index = {r["id"]: r for session in sessions for r in session["rows"]}
    yield "continued", continued, [index[r["id"]] for r in labels]
    reserve = root / "reserve"
    checked(reserve / "SOURCE.txt", "a0ffffcb2ca0bccfb5b211fb99e2f89e0ebb3dc07d663e17a64e45054492c841")
    rows = json.loads(checked(reserve / "index.json",
                             "f1aca49c40d5c6cbd3fba7a6cfabd2661bc41aabea685c12beb99a5dcf50c70a"))
    yield "smoothed", reserve / "smoothed", rows


def summarize(samples):
    """Count each speaker once per outcome. A person can have both outcomes."""
    rows = [r for _, r in samples]
    measured = [r.peak for r in rows if r.peak is not None]
    return dict(clips=len(rows), quiet=sum(r.quiet for r in rows),
                speakers=len({s for s, _ in samples}),
                speakers_with_quiet=len({s for s, r in samples if r.quiet}),
                speakers_with_kept=len({s for s, r in samples if not r.quiet}),
                bypassed=len(rows) - len(measured), frozen=sum(r.raw <= .5 for r in rows),
                min_peak=min(measured, default=None), max_peak=max(measured, default=None))


def speaker(name, row):
    if name.startswith("phone_"):
        return ("LipType", row["speaker"])
    if name.startswith("tal_"):
        return ("TaL", speaker_split.speaker(row["id"]))
    return ("SoniSpeech", 1)


def audit(root, historical=False):
    folder = root / "rest-hold/dev"
    counts = rest_hold.verify(folder)
    controls = json.loads(checked(folder / "index.json", rest_hold.INDEX))["clips"]
    negatives = {}
    for group in counts:
        samples = [(r["take"], score(folder / group, r)) for r in controls if r["group"] == group]
        negatives[group] = summarize(samples)
    groups, short = {}, []
    for name, directory, rows in messages(root, historical):
        samples = [(speaker(name, r), score(directory, r)) for r in rows]
        groups[name] = samples
        short.extend(s for r, s in zip(rows, samples) if r["frames"] <= 50)
    all_rows = [r for rows in groups.values() for r in rows]
    phones = [r for name, rows in groups.items() if name.startswith("phone_") for r in rows]
    require(len(groups["tal_dev"]) == 97 and len(groups["phone_dev"]) == 368
            and len(all_rows) == (3217 if historical else 465), "Changed message counts")
    # Rank using the independent raw-motion baseline, including bypassed clips.
    slow = sorted(phones, key=lambda pair: pair[1].raw)[:(len(phones) + 9) // 10]
    total = summarize(all_rows)
    retained = 1 - total["quiet"] / total["clips"]
    balanced = {name: (retained + stats["quiet"] / stats["clips"]) / 2
                for name, stats in negatives.items()}
    return dict(historical=historical, messages={k: summarize(v) for k, v in groups.items()},
                all_messages=total, up_to_two_seconds=summarize(short),
                phone_lowest_raw_decile=summarize(slow),
                development_controls=negatives, balanced_accuracy=balanced)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.add_argument("--historical", action="store_true")
    args = cli.parse_args()
    print(json.dumps(audit(Path("/tmp/ls5k"), args.historical), indent=2, allow_nan=False))
