"""Blind stock Auto-AVSR prediction on the provisional public SSR7000 proxy.

From /work after verifying the worker index, with pinned stock base.pth:

    python -Bu prime/ssr_decode.py --public-data-only --index-sha256 PIN

No labels, training, tuned weights, audio or external language model. Return
ssr/index.json and ssr-proxy-predictions.json for scoring only on the Mac.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import sys
import time

import torch

if __package__:
    from . import lm_fusion as fusion, ssr_proxy as proxy
else:
    import lm_fusion as fusion
    import ssr_proxy as proxy

ARM = "stock_zero"
WIDTH = BATCH = 6


def stock_files():
    """Match the vendor and file checks in lm_fusion.visual_model, omitting the prior."""
    vendor = fusion.ft.SERVER / "vendor/auto_avsr"
    espnet = vendor / "espnet"
    digest = sha256()
    for path in sorted(espnet.rglob("*.py")):
        proxy.require(path.is_file() and path.resolve() == path, "linked Auto-AVSR source")
        digest.update(path.relative_to(espnet).as_posix().encode() + b"\0"
                      + sha256(path.read_bytes()).digest())
    proxy.require(digest.hexdigest() == fusion.ESPNET, "changed Auto-AVSR vendor source")
    spm = vendor / "spm/unigram"
    units = spm / "unigram5000_units.txt"
    base = Path("base.pth")
    for path, expected in ((units, fusion.public.UNITS), (spm / "unigram5000.model", fusion.public.TOKENIZER),
                           (base, fusion.paired.BASE)):
        proxy.require(fusion.ft.public_path(path) == path.absolute() and path.is_file()
                      and fusion.paired.digest(path) == expected, "changed base model or vocabulary")
    return vendor, units, base


def stock():
    # fusion.visual_model() always overlays prior.pt. Use its pinned stock
    # loader directly, stopping before any parameter replacement.
    vendor, units, base = stock_files()
    os.environ.update(AUTO_AVSR_ROOT=str(vendor), LIPSYNC_MODEL=str(base.resolve()))
    sys.path.insert(0, str(vendor))
    from avsr import Recognizer
    model = Recognizer(training=True)  # Disables the optional audio reader.
    proxy.require(model.audio is None, "audio reader must be absent")
    fusion.verify_tokens(model.tokens, model.video, units)
    model.video.float().eval().requires_grad_(False).cuda()
    return model


@torch.inference_mode()
def decode(root, rows, model):
    """Same frontend padding, length ordering and beam pass as session_transfer."""
    proxy.validate_index(rows)
    active = sorted((r for r in rows if r["frames"]), key=lambda r: r["frames"])
    guesses = {}
    for start in range(0, len(active), BATCH):
        group = active[start:start+BATCH]
        records = [(r["frames"], root/r["path"], bytes.fromhex(r["sha256"]), None) for r in group]
        features = fusion.ft.frontend(model.video, records, "cuda")
        proxy.require(features.dtype == torch.float32 and torch.isfinite(features).all().item(),
                      "non-finite or reduced-precision visual features")
        inputs = [(x[:r["frames"]].clone(), None) for r, x in zip(group, features, strict=True)]
        paths = fusion.beam.predict(model, [(inputs, [])], WIDTH)
        for row, choices in zip(group, paths, strict=True):
            proxy.require(isinstance(choices, list) and 1 <= len(choices) <= 3
                          and isinstance(choices[0], str) and len(choices[0]) <= 2048, "invalid beam result")
            guesses[row["id"]] = choices[0]
    return [dict(id=r["id"], hypothesis=guesses[r["id"]] if r["frames"] else "") for r in rows]


def predict(root, pin):
    proxy.require(fusion.ft.public_path(root) == root.absolute(), "expected unlinked public proxy folder")
    # Check every crop, the blind schema and complete inventory before loading weights.
    rows = proxy.verify(root, pin)
    proxy.require((fusion.WIDTH, fusion.BATCH) == (WIDTH, BATCH) == (6, 6), "unexpected beam settings")
    proxy.require(torch.cuda.is_available(), "use the public CUDA worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    torch.set_float32_matmul_precision("highest")
    torch.backends.cuda.matmul.allow_tf32 = False
    torch.backends.cudnn.allow_tf32 = False
    model = stock()
    guesses = decode(root, rows, model)
    return dict(index_sha256=pin, arms={ARM: guesses})


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--root", type=Path, default=Path("ssr"))
    cli.add_argument("--index-sha256", required=True)
    cli.add_argument("--output", type=Path, default=Path("ssr-proxy-predictions.json"))
    args = cli.parse_args()
    os.umask(0o077)
    proxy.require(fusion.ft.public_path(args.output) == args.output.absolute()
                  and not args.output.resolve().is_relative_to(args.root.resolve())
                  and not args.output.exists() and not args.output.is_symlink(), "use a new output outside ssr")
    start = time.monotonic()
    packet = predict(args.root, args.index_sha256)
    data = proxy.encode(packet)
    proxy.publish(args.output, data)
    print(json.dumps(dict(study=proxy.PROXY, arm=ARM, base_sha256=fusion.paired.BASE,
                          index_sha256=args.index_sha256, batch=BATCH, width=WIDTH,
                          precision="fp32", external_lm=False, prior=False,
                          clips=len(packet["arms"][ARM]), seconds=round(time.monotonic()-start, 3),
                          predictions_sha256=sha256(data).hexdigest())))


if __name__ == "__main__":
    main()
