"""Export a sparse Auto-AVSR fine-tune for an isolated Mac reader study.

From server/:
    .venv/bin/python prime/export_tuned.py epoch-001.pt --output /tmp/trial/MacReader.safetensors

The weights in each packet are full replacement parameters, not additive
deltas. Use the existing Mac decoder and tokens. Leave LIPSYNC_STUDY_PROJECTION
unset to evaluate the projection bundled in the resulting reader.
"""

import argparse
import hashlib
from pathlib import Path
import sys

import torch

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER))
BASE = SERVER / "models/vsr_trlrs2lrs3vox2avsp_base.pth"
# The Mac app's frozen attention decoder and token order belong to this release.
BASE_SHA256 = "fbf7cd70ff1c0e694b3030fb779dbb4570f04e4b841d62f9296c229e94878ddb"
TRAINABLE = ("proj_encoder.", "encoder.encoders.", "encoder.after_norm.")


def load_updates(checkpoint, base):
    with base.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    if digest != BASE_SHA256:
        raise ValueError("Base is incompatible with the frozen Mac decoder")
    packet = torch.load(checkpoint, weights_only=True, map_location="cpu")
    if not isinstance(packet, dict) or packet.get("base_sha256") != digest:
        raise ValueError("Checkpoint does not match the stock model SHA-256")
    weights = packet.get("weights")
    if not isinstance(weights, dict) or not weights:
        raise ValueError("Expected nonempty replacement weights")
    return weights


@torch.no_grad()
def apply_updates(video, weights):
    """Allow parameters only. Reject decoder, CTC, frontend and BN buffers."""
    params = dict(video.named_parameters())
    for name, value in weights.items():
        if not isinstance(name, str) or not name.startswith(TRAINABLE) or name not in params:
            raise ValueError(f"Unknown or frozen parameter: {name}")
        if (not isinstance(value, torch.Tensor) or value.layout != torch.strided
                or value.dtype not in (torch.float16, torch.bfloat16, torch.float32)
                or value.shape != params[name].shape):
            raise ValueError(f"Invalid tensor: {name}")
        if not torch.isfinite(value.half()).all():
            raise ValueError(f"Parameter cannot be represented as FP16: {name}")
    for name, value in weights.items():
        params[name].copy_(value)


def check_destination(output):
    target = output.resolve()
    if (target.suffix != ".safetensors" or target.is_relative_to(SERVER / "models")
            or any(parent.suffix.lower() == ".app" for parent in target.parents)):
        raise ValueError("Use a study .safetensors path outside server/models and app bundles")
    if output.is_symlink() or target.exists():
        raise ValueError("Choose a new study output path")


@torch.no_grad()
def export(checkpoint, output, base=BASE):
    check_destination(output)
    weights = load_updates(checkpoint, base)
    from avsr import load_model

    video = load_model(base, 5049, "video")
    apply_updates(video, weights)
    print(f"Applied {len(weights)} replacement tensors from {checkpoint.name}.")
    del weights
    write_reader(video, output)


@torch.no_grad()
def write_reader(video, output):
    """Export a frozen study reader. A personalized encoder is itself private."""
    check_destination(output)
    if video.training or any(p.requires_grad for p in video.parameters()) or any(
            m._forward_hooks for m in video.modules()):
        raise ValueError("Fold updates into an isolated frozen reader before export")
    import mlx.core as mx
    from benchmark_quantization import export as export_reader
    from export_mlx import LipReader, visual_weights

    # Production fusion, relative positions, QKV layout and 64-wide affine groups.
    reader = visual_weights(LipReader(video, adapter=None).eval())
    # Fused BN and projected relative positions can still overflow after folding.
    if not mx.all(mx.stack([mx.all(mx.isfinite(t)) for t in reader.values()])).item():
        raise ValueError("Non-finite values in folded FP16 reader")
    export_reader(reader, output, bits=6)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--base", type=Path, default=BASE)
    args = parser.parse_args()
    torch.set_num_threads(1)
    try:
        export(args.checkpoint, args.output, args.base)
    except (OSError, ValueError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
