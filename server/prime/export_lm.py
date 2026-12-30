"""Export the frozen, public English LM for the optional Mac research decoder.

From server/ run .venv/bin/python -B prime/export_lm.py. The default scratch
directory is /tmp/ls5k/lm-native. No visual model, recordings or network needed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory

import torch

if __package__:
    from . import lm_fusion
else:
    import lm_fusion


ROOT = Path("/tmp/ls5k/lm-native")
METADATA = dict(format="lipsync-english-v1", weights_sha256=lm_fusion.WEIGHTS,
                units_sha256=lm_fusion.public.UNITS)


@torch.inference_mode()
def parameters(model):
    """Fold the position-independent input transform and fuse the Q/K/V projections."""
    # ESPnet uses no positional signal here. Apply the input norm (eps 1e-5)
    # and ReLU in the checkpoint's original precision, once per vocabulary item.
    arrays = {"embedding": model.encoder.embed(model.embed.weight)}

    def pair(key, *layers):
        for name in ("weight", "bias"):
            values = [getattr(layer, name) for layer in layers]
            arrays[f"{key}.{name}"] = torch.cat(values) if len(values) > 1 else values[0]

    for index, layer in enumerate(model.encoder.encoders):
        prefix = f"layers.{index}."
        attention = layer.self_attn
        pair(prefix + "qkv", attention.linear_q, attention.linear_k, attention.linear_v)
        pair(prefix + "out", attention.linear_out)
        pair(prefix + "norm_mha", layer.norm_mha)
        pair(prefix + "norm_ff", layer.norm_ff)
        pair(prefix + "up", layer.feed_forward.w_1)
        pair(prefix + "down", layer.feed_forward.w_2)
    pair("norm", model.encoder.after_norm)
    pair("decoder", model.decoder)
    for name, tensor in arrays.items():
        half = tensor.half().contiguous()
        if not torch.isfinite(half).all():
            raise ValueError(f"Nonfinite FP16 values in {name}")
        arrays[name] = half
    return arrays


def export(archive, output):
    # Resolve /tmp (a symlink on macOS) without following either leaf symlink.
    source = archive.parent.resolve(strict=True) / archive.name
    destination = output.parent.resolve(strict=True) / output.name
    if (destination.suffix != ".safetensors" or destination.is_symlink()
            or lm_fusion.ft.public_path(destination) != destination or destination == source):
        raise ValueError("Expected a separate, public .safetensors destination")
    # load_lm verifies the size, ZIP and both member SHA-256 pins before a
    # CPU-only weights_only=True load, then checks config, keys, types and shapes.
    weights = parameters(lm_fusion.load_lm(source))
    import mlx.core as mx
    mx.set_default_device(mx.cpu)
    tensors = {name: mx.array(tensor.numpy()) for name, tensor in weights.items()}
    with TemporaryDirectory(dir=destination.parent) as folder:
        pending = Path(folder) / destination.name
        mx.save_safetensors(str(pending), tensors, metadata=METADATA)
        pending.chmod(0o600)
        saved, metadata = mx.load(str(pending), return_metadata=True)
        if (saved.keys() != tensors.keys() or metadata != METADATA or any(
                saved[k].dtype != mx.float16 or saved[k].shape != value.shape
                or not mx.array_equal(saved[k], value).item() for k, value in tensors.items())):
            raise ValueError("Exported LM did not pass round-trip verification")
        with pending.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        pending.replace(destination)
    return dict(**METADATA, archive_sha256=lm_fusion.ARCHIVE, sha256=digest,
                bytes=destination.stat().st_size, tensors=len(tensors))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--archive", type=Path, default=ROOT / "lm_en_subword.zip")
    cli.add_argument("--output", type=Path, default=ROOT / "English.safetensors")
    args = cli.parse_args()
    os.umask(0o077)
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    print(json.dumps(export(args.archive, args.output), sort_keys=True))
