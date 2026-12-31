"""Offline diagnostic for saved 128x128 Practice mouth crops. No inference or upload.

  server/.venv/bin/python scripts/recrop_wide.py "$HOME/Library/Application Support/LipSync/Practice-v1/session-1"

Default is a read-only audit of the first 16 accepted takes. --output NEW_DIR
writes numbered 88x88 crops there without prompts. These are sensitive local
recordings. The original captures are never altered. Earlier clips require an
approximate eye-center fit. Even with all six corners, interpolating a second
time from 128x128 is not equivalent to sampling the original sensor plane.
"""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re

import numpy as np

# Complex numbers encode pixel coordinates x + iy in the source image. A
# rotation and uniform scale are a single multiplication by dx + i*dy.
REFERENCE = np.array([92.522+94.369j, 112.772+94.944j, 145.525+94.535j, 166.677+93.566j,
                      107.168+157.196j, 152.193+156.987j])
GRID = (np.arange(88) - 43.5)[None, :] + 1j*(np.arange(88) - 43.5)[:, None]


def point(pair):
    x, y = pair
    value = complex(x, y)
    if not np.isfinite(value):
        raise ValueError("Non-finite landmark")
    return value


def timeline(samples):
    """Mirror HoldFrames startup and FrameTimeline nearest slots, skipping duplicate detections."""
    time = np.array([s["seconds"] for s in samples], dtype=float)
    if not np.isfinite(time).all() or not 5 <= len(time) <= 375 or np.any(np.diff(time) <= 0):
        raise ValueError("Invalid timestamps")
    pairs = np.flatnonzero(np.diff(time) <= .2)
    if not len(pairs):
        raise ValueError("Missing startup pair")
    start = pairs[0]
    micros = np.floor((time[start:] - time[start]) * 1_000_000 + .5).astype(np.int64)
    slots = (micros + 20_000) // 40_000
    slots, source = np.unique(slots, return_index=True)
    if len(slots) < 5 or slots[-1] >= 375 or np.any(np.diff(slots) > 6):
        raise ValueError("Invalid video timeline")
    # Every missing slot repeats the preceding observation, never an interpolated pose.
    return source + start, np.searchsorted(slots, np.arange(slots[-1] + 1), side="right") - 1


def transforms(marks):
    full = all(m.get("faceMean") is not None and len(m.get("eyeCorners") or []) == 4 for m in marks)
    # For legacy metadata, collapse each reference eye to its midpoint, using
    # equal leverage per eye and mouth corner. Never invent undetected corners.
    ref = REFERENCE if full else np.r_[REFERENCE[:4].reshape(2, 2).mean(axis=1), REFERENCE[4:]]
    ref = ref - ref.mean()
    stable, anchors, lips = [], [], []
    use_nose = all(m.get("nose") is not None for m in marks)
    for m in marks:
        mouth = [point(p) for p in m["lips"]]
        if len(mouth) < 2:
            raise ValueError("Missing lip contour")
        if full:
            eyes = [point(p) for p in m["eyeCorners"]]
            anchors.append(point(m["faceMean"]))
        else:
            eyes = [point(m["leftEye"]), point(m["rightEye"])]
            anchors.append(np.mean(eyes + ([point(m["nose"])] if use_nose else [])))
        stable.append(eyes + [min(mouth, key=lambda p: p.real), max(mouth, key=lambda p: p.real)])
        lips.append(np.mean(mouth))
    stable, anchors, lips = map(np.asarray, (stable, anchors, lips))
    centers, scales = [], []
    for i in range(len(marks)):
        radius = min(i, 6, len(marks)-1-i)
        window = slice(i-radius, i+radius+1)
        centers.append(lips[window].mean() + anchors[i] - anchors[window].mean())
        # The reference is centered, so the translation term drops out.
        scales.append(np.vdot(ref, stable[window].mean(axis=0))/np.vdot(ref, ref).real)
    return ("six-corner" if full else "eye-center-proxy"), np.asarray(centers), np.asarray(scales)


def sample(wide, center, scale):
    xy = 63.5 + 63.5j + center + scale*GRID
    x, y = xy.real, xy.imag
    if not (x.min() >= 0 and y.min() >= 0 and x.max() <= 127 and y.max() <= 127):
        raise ValueError("Transformed mouth falls outside the saved margin")
    ix, iy = np.minimum(x.astype(int), 126), np.minimum(y.astype(int), 126)
    a, b = x - ix, y - iy
    upper = wide[iy, ix]*(1-a) + wide[iy, ix+1]*a
    lower = wide[iy+1, ix]*(1-a) + wide[iy+1, ix+1]*a
    return np.floor(upper*(1-b) + lower*b + .5).astype(np.uint8)


def levels(pixels, limited):
    if not limited:
        return pixels
    return np.clip(((pixels.astype(np.int32) - 16)*255 + 109)//219, 0, 255).astype(np.uint8)


def recrop(meta, wide, native):
    samples = meta["observations"]
    if wide.shape != (len(samples), 128, 128):
        raise ValueError("Wide frame count mismatch")
    source, slots = timeline(samples)
    limited = meta["limitedRange"]
    original = levels(wide[source, 20:108, 20:108], limited)
    if not np.array_equal(original[slots], native):
        raise ValueError("Native frames disagree with the reconstructed timeline")
    marks = [samples[i]["landmarks"] for i in source]
    native_center = np.array([point(m["center"]) for m in marks])
    native_scale = np.array([point((m["dx"], m["dy"])) for m in marks])
    mode, center, scale = transforms(marks)
    if np.any(abs(native_scale) < 1e-6) or np.any(abs(scale) < 1e-6):
        raise ValueError("Degenerate crop scale")
    offset = (center - native_center) / native_scale
    ratio = scale / native_scale
    output = np.stack([sample(wide[k], shift, zoom) for k, shift, zoom in zip(source, offset, ratio, strict=True)])
    # Second differences of the eye midpoint in output-pixel coordinates.
    # This measures registration jitter only. Eyes also drive the alignment,
    # so a smaller number is not independent evidence of better recognition.
    eyes = np.array([(point(m["leftEye"])+point(m["rightEye"]))/2 for m in marks])
    def jitter(c, s):
        return float(np.abs(np.diff((eyes-c)/s, n=2)).mean())
    stats = dict(mode=mode, observations=len(source), frames=len(slots),
                 native=jitter(native_center, native_scale), recrop=jitter(center, scale))
    return levels(output, limited)[slots], stats


def study(session, count, output=None):
    folder = re.fullmatch("session-([1-4])", session.name)
    if not folder or not 1 <= count <= 71:
        raise ValueError("Expected a Practice session and a positive take count")
    number = int(folder.group(1))
    if output:
        if output.resolve().is_relative_to(session.parent.resolve()):
            raise ValueError("Choose a new private directory outside the Practice archive")
        output.mkdir(mode=0o700)
    scores = []
    for i in range(count):
        take = session / f"take-{i}"
        if take.is_symlink() or any((take / f).is_symlink() for f in ("metadata.json", "wide.gray", "native.gray")):
            raise ValueError("Linked Practice input")
        meta = json.loads((take / "metadata.json").read_bytes())
        if (meta["accepted"] is not True or meta["session"] != number or meta["index"] != i
                or meta["mode"] != "silent" or meta["split"] != ("train" if number <= 2 else "evaluation")):
            raise ValueError("Unexpected Practice input")
        wide = np.fromfile(take / "wide.gray", dtype=np.uint8).reshape(-1, 128, 128)
        native = np.fromfile(take / "native.gray", dtype=np.uint8).reshape(-1, 88, 88)
        pixels, score = recrop(meta, wide, native)
        scores.append(score)
        if output:
            with (output / f"{i}.gray").open("xb") as f:
                f.write(pixels.tobytes())
    result = dict(takes=count, modes=Counter(s["mode"] for s in scores),
                  observations=sum(s["observations"] for s in scores), frames=sum(s["frames"] for s in scores),
                  meanEyeMidpointSecondDifferencePx={k: float(np.mean([s[k] for s in scores]))
                                                     for k in ("native", "recrop")},
                  lowerJitterTakes=sum(s["native"] > s["recrop"] for s in scores))
    if output:
        (output / "summary.json").write_text(json.dumps(result))
    return result


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("session", type=Path)
    parser.add_argument("--count", type=int, default=16)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    print(json.dumps(study(args.session, args.count, args.output)))
