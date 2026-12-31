"""Publish the selected visual projection for the Mac MLX reader.

LSPROJ1 is a fixed-size, little-endian file. Its header is an 8-byte magic,
a SHA-256 fingerprint of unchanged FP16 model parameters and a SHA-256 of the
payload. The payload is a complete row-major FP16 [768,512] projection.
This replaces even a bundled personalized projection without stacking deltas.
"""

import hashlib
import os
from pathlib import Path

from samples import atomic_writer, speaker_dir

MAGIC = b"LSPROJ1\0"
# Same order as MLXReader. These arrays survive LoRA folding unchanged.
FINGERPRINT = (
    ("proj_encoder.bias", 768),
    ("encoder.after_norm.weight", 768),
    ("encoder.after_norm.bias", 768),
    ("ctc.ctc_lo.bias", 5049),
)


def export_projection(speaker: str, output: Path) -> Path:
    """Atomically publish the active adapter or the original stock projection."""
    import torch
    path = speaker_dir(speaker) / "adapter.pt"
    adapter = torch.load(path, map_location="cpu", weights_only=True) if path.is_file() else None
    return write_projection(adapter, output)


def write_projection(adapter, output: Path) -> Path:
    """Stage stock (None) or a supplied adapter without changing the speaker store."""
    import torch

    def tensor(mapping, name, shape):
        value = mapping.get(name)
        if not isinstance(value, torch.Tensor) or value.shape != shape or value.dtype != torch.float32:
            raise ValueError(f"Invalid projection export parameter {name}")
        return value.detach().contiguous()

    def fp16_bytes(value):
        half = value.half()
        if not torch.isfinite(half).all():
            raise ValueError("Non-finite projection export parameter")
        return half.numpy().astype("<f2", copy=False).tobytes()

    # Map the checkpoint so this worker only reads the necessary parameters.
    base = torch.load(os.environ["LIPSYNC_MODEL"], map_location="cpu", weights_only=True, mmap=True)
    weight = tensor(base, "proj_encoder.weight", (768, 512))
    fingerprint = hashlib.sha256()
    for key, size in FINGERPRINT:
        fingerprint.update(fp16_bytes(tensor(base, key, (size,))))

    if adapter is not None:
        if adapter.get("base_id") != hashlib.sha256(weight.numpy().tobytes()).hexdigest():
            raise ValueError("The speaker adapter belongs to a different checkpoint")
        up = tensor(adapter["weights"], "up.weight", (768, 8))
        down = tensor(adapter["weights"], "down.weight", (8, 512))
        weight = weight + up @ down

    payload = fp16_bytes(weight)
    with atomic_writer(output) as out:
        out.write(MAGIC + fingerprint.digest() + hashlib.sha256(payload).digest())
        out.write(payload)
    return output
