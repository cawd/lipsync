"""Private Mac study. Blend only visual Conformer blocks before 6-bit export.

From the project root:
nice -n 15 server/.venv/bin/python -B server/prime/interpolate_local.py \
    --checkpoint /path/to/public.pt --fractions 0 0.1 0.25

Outputs contain the personal projection and stay in a private /tmp directory.
Use a fresh isolated replay for each reader. Never upload these weights.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import time

import torch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from export_tuned import BASE, SERVER, load_updates
from avsr import load_model
from local_transfer import previous_weight


@torch.no_grad()
def export_fraction(weights, projection, fraction, output):
    from benchmark_quantization import export
    from export_mlx import LipReader, visual_weights

    # Load clean parameters for every trial. LipReader folds the weights and
    # consumes the relative position matrices, so a used module cannot be reused.
    video = load_model(BASE, 5049, "video")
    payload = previous_weight(projection, video.state_dict())
    parameters = dict(video.named_parameters())
    blocks = {name for name in parameters if name.startswith("encoder.encoders.")}
    if not blocks.issubset(weights):
        raise ValueError("Expected all twelve public encoder blocks.")
    for key in sorted(blocks):
        source, learned = parameters[key], weights[key]
        if source.shape != learned.shape or not torch.isfinite(learned).all():
            raise ValueError("Invalid learned encoder parameter.")
        source.lerp_(learned.float(), fraction)
    # Keep the stock projection bias, final normalization, CTC, decoder and
    # frontend fixed. The personal file stores an absolute projection matrix.
    video.proj_encoder.weight.copy_(torch.frombuffer(bytearray(payload), dtype=torch.float16).view(768, 512))
    reader = visual_weights(LipReader(video, adapter=None).eval())
    export(reader, output, bits=6)
    with output.open("rb") as stream:
        size = int.from_bytes(stream.read(8), "little")
        header = json.loads(stream.read(size))
        for key, value in (("projection.weight", payload),
                           ("projection.bias", video.proj_encoder.bias.half().numpy().tobytes()),
                           ("norm.weight", video.encoder.after_norm.weight.half().numpy().tobytes()),
                           ("norm.bias", video.encoder.after_norm.bias.half().numpy().tobytes())):
            first, end = header[key]["data_offsets"]
            stream.seek(8 + size + first)
            if stream.read(end-first) != value:
                raise ValueError("Frozen weights changed during export.")
        stream.seek(0)
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", type=Path, required=True)
    parser.add_argument("--projection", type=Path, default=SERVER / "data/eval5k/personal.bin")
    parser.add_argument("--fractions", type=float, nargs="+", default=[0., .1, .25])
    args = parser.parse_args()
    if not all(0 <= a <= 1 for a in args.fractions) or len(set(args.fractions)) != len(args.fractions):
        parser.error("Choose distinct fractions from zero through one.")
    os.umask(0o077)
    torch.set_num_threads(2)
    torch.set_num_interop_threads(1)
    weights = load_updates(args.checkpoint, BASE)
    directory = Path(tempfile.mkdtemp(dir="/tmp", prefix="lipsync-interpolate-"))
    print("Private directory", directory, flush=True)
    with (directory / "exports.jsonl").open("x") as reports:
        for alpha in args.fractions:
            start = time.monotonic()
            target = directory / f"fraction-{alpha}.safetensors"
            digest = export_fraction(weights, args.projection, alpha, target)
            record = json.dumps(dict(fraction=alpha, file=target.name, sha256=digest,
                                     seconds=round(time.monotonic()-start, 3)))
            print(record, file=reports, flush=True)
            print(record, flush=True)


if __name__ == "__main__":
    main()
