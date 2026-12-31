"""Export FP16 visual Auto-AVSR weights for the native MLX Swift reader.

Run from server/ with the model dependencies, coremltools, and mlx installed:
    .venv/bin/python export_mlx.py

The selected adapter is merged into the projection. Keep the export private.
Use tokens.json from the same checkpoint's Core ML export.
"""

import argparse
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory

import mlx.core as mx
import torch
from torch.nn.utils import fuse_conv_bn_eval

from avsr import Recognizer
from export_coreml import LipReader, MODELS


def visual_weights(reader):
    """Match the fused operations and NHWC layouts in benchmark_mlx.mlx_reader."""
    weights = {}

    def tensor(key, value):
        weights[key] = mx.array(value.detach().contiguous().numpy(), dtype=mx.float16)

    def pair(prefix, weight, bias):
        tensor(prefix + ".weight", weight)
        tensor(prefix + ".bias", bias)

    def linear(prefix, layer):
        # Pointwise convolutions have a final singleton kernel axis.
        pair(prefix, layer.weight.flatten(1), layer.bias)

    def fused(prefix, conv, norm):
        layer = fuse_conv_bn_eval(conv, norm)
        pair(prefix, layer.weight.permute(0, 2, 3, 1), layer.bias)

    pair("stem", reader.kernel.permute(0, 2, 3, 1), reader.bias)
    trunk = reader.trunk
    blocks = [block for stage in (trunk.layer1, trunk.layer2, trunk.layer3, trunk.layer4)
              for block in stage]
    for i, block in enumerate(blocks):
        fused(f"trunk.{i}.conv1", block.conv1, block.bn1)
        fused(f"trunk.{i}.conv2", block.conv2, block.bn2)
        if block.downsample is not None:
            fused(f"trunk.{i}.skip", *block.downsample)
    linear("projection", reader.projection)
    for i, layer in enumerate(reader.layers):
        prefix = f"layers.{i}."
        for name in ("norm_ff_macaron", "norm_mha", "norm_conv", "norm_ff", "norm_final"):
            norm = getattr(layer, name)
            pair(prefix + name, norm.weight, norm.bias)
        for name in ("feed_forward_macaron", "feed_forward"):
            ff = getattr(layer, name)
            linear(prefix + name + ".w_1", ff.w_1)
            linear(prefix + name + ".w_2", ff.w_2)
        att = layer.self_attn.attention
        qkv = (att.linear_q, att.linear_k, att.linear_v)
        pair(prefix + "qkv", torch.cat([p.weight for p in qkv]), torch.cat([p.bias for p in qkv]))
        linear(prefix + "out", att.linear_out)
        tensor(prefix + "u", att.pos_bias_u[:, None, :])
        tensor(prefix + "v", att.pos_bias_v[:, None, :])
        tensor(prefix + "positions", layer.self_attn.positions[0])
        conv = layer.conv_module
        linear(prefix + "pointwise1", conv.pointwise_cov1)
        linear(prefix + "pointwise2", conv.pointwise_cov2)
        depthwise = fuse_conv_bn_eval(conv.depthwise_conv, conv.norm)
        pair(prefix + "depthwise", depthwise.weight.transpose(1, 2), depthwise.bias)
    pair("norm", reader.norm.weight, reader.norm.bias)
    linear("ctc", reader.ctc)
    return weights


@torch.no_grad()
def export(speaker):
    torch.set_num_threads(4)
    recognizer = Recognizer(training=True)
    adapter = recognizer.adapter_for(speaker) if speaker else None
    if json.loads((MODELS / "tokens.json").read_text()) != recognizer.tokens:
        raise ValueError("Re-export tokens.json using export_coreml.py for this checkpoint.")
    print("Folding speaker adapter." if adapter else "Using base model.")
    weights = visual_weights(LipReader(recognizer.video, adapter).eval())
    del recognizer, adapter
    path = MODELS / "LipReader.safetensors"
    with TemporaryDirectory(dir=MODELS) as tmp:
        pending = Path(tmp) / path.name
        mx.save_safetensors(str(pending), weights)
        saved = mx.load(str(pending))
        if saved.keys() != weights.keys() or any(
            saved[k].dtype != mx.float16 or saved[k].shape != v.shape
            or not mx.array_equal(saved[k], v).item() for k, v in weights.items()
        ):
            raise ValueError("Exported weights failed round-trip validation.")
        pending.replace(path)
    print(f"Verified {len(weights)} FP16 tensors in {path.name} ({path.stat().st_size:,} bytes).")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--speaker", default="parker", help="Use an empty string for stock weights.")
    os.environ.setdefault("LIPSYNC_MODEL", str(MODELS / "vsr_trlrs2lrs3vox2avsp_base.pth"))
    export(parser.parse_args().speaker)
