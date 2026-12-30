"""Test-time feature fusion for public clips only. No second decoder pass.

Run on the frozen prior and the 97-clip developer set. Freeze a single policy
before using --test. The transcript is available only for aggregate scoring.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
from types import SimpleNamespace

import torch
if __package__:
    from . import attention_eval as beam
    from .export_tuned import apply_updates, load_updates
    from .pooled_study import SPLIT, PUBLIC_PRIOR
else:
    import attention_eval as beam
    from export_tuned import apply_updates, load_updates
    from pooled_study import SPLIT, PUBLIC_PRIOR

TEST = "6d1d9fbea187fc454ec7580862337a984485d0828e6571f0ba434b08dbd2b4eb"
POLICIES = ("native", "mirror", "blend", "offset", "combined")


def fuse(name, original, mirror, shifted):
    if not original.shape == mirror.shape == shifted.shape:
        raise ValueError("Unaligned views")
    if name == "native":
        return original
    if name == "mirror":
        return mirror
    if name == "blend":
        return original.lerp(mirror, .5)
    if name == "offset":
        return original.lerp(shifted, .5)
    if name == "combined":
        return original.lerp(mirror.lerp(shifted, .5), .5)
    raise ValueError("Unknown view")


@torch.inference_mode()
def compare(folder, views, expected):
    from avsr import Recognizer
    base, source = Path("base.pth"), Path("prior.pt")
    with source.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != PUBLIC_PRIOR:
            raise ValueError("Wrong prior")
    os.environ["LIPSYNC_MODEL"] = str(base)
    model = Recognizer(training=True)
    apply_updates(model.video, load_updates(source, base))
    model.video.eval().cuda()
    rows, split = beam.ev.ft.dataset(SimpleNamespace(data=folder, limit=None), model)
    if split != expected:
        raise ValueError("Invalid split")
    labels = json.loads((folder / "manifest.json").read_text())
    ordered = sorted(zip(rows, labels, strict=True), key=lambda pair: pair[0][0])
    batches = []
    for start in range(0, len(ordered), 6):
        chunk, refs = zip(*ordered[start:start+6])
        # Hold all views in identical sample order and strip padded frames.
        features = [beam.ev.ft.frontend(model.video, chunk, "cuda", mirror=m, shift=s)
                    for m, s in [(False, False), (True, False), (True, True)]]
        items = [tuple(x[i, :r[0]] for x in features) for i, r in enumerate(chunk)]
        batches.append((items, [r["reference"] for r in refs]))
    for name in views:
        chosen = [([(fuse(name, *sample), None) for sample in items], refs)
                  for items, refs in batches]
        results = beam.predict(model, chosen, 6)
        metrics = beam.summarize(chosen, results)
        if name == "native" and metrics["errors"] != (435 if expected == SPLIT else 560):
            raise ValueError("Could not reproduce the original score")
        print(json.dumps(dict(view=name, split=split, **metrics)), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", action="store_true", required=True)
    # Offset uses the clip hash to study perturbations. Only deterministic
    # horizontal flip and flip fusion are candidates for release.
    parser.add_argument("--test", choices=("blend", "mirror"))
    args = parser.parse_args()
    torch.set_num_threads(1)
    if args.test:
        compare(Path("test"), ("native", args.test), TEST)
    else:
        compare(Path("dev"), POLICIES, SPLIT)
