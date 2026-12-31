"""Export an iOS 17+ visual-only Auto-AVSR CTC reader with a folded speaker adapter.

Run from server with .venv/bin/python export_coreml.py --verify. No sample data
or unmerged adapter weights are embedded. Treat the personalized export as private.
"""

import argparse
import gc
import json
import os
from pathlib import Path
from time import perf_counter

import coremltools as ct
import numpy as np
import torch
from torch import nn
from torch.nn import functional as F

from avsr import Recognizer
from samples import load_samples

MODELS = Path(__file__).resolve().parent / "models"
MIN_T, MAX_T = 5, 375


class RelativeAttention(nn.Module):
    """Cache position projections once, with a dynamic centered slice per clip."""

    def __init__(self, attention, positions):
        super().__init__()
        projected = attention.linear_pos(positions)
        self.heads = attention.h
        self.register_buffer("positions", projected.view(1, -1, self.heads, attention.d_k)
                             .permute(0, 2, 3, 1).contiguous())
        self.attention = attention
        del attention.linear_pos

    def forward(self, query, key, value, pos_emb, mask):
        attention = self.attention
        t = query.size(1)
        q, k, v = attention.forward_qkv(query, key, value)
        p = self.positions[:, :, :, MAX_T - t:MAX_T + t - 1]
        content = (q + attention.pos_bias_u[:, None, :]) @ k.transpose(-1, -2)
        relative = (q + attention.pos_bias_v[:, None, :]) @ p
        # Equivalent to ESPnet's rel_shift without dynamically constructing
        # zeros or deriving the final slice length from a symbolic floor-divide.
        padded = F.pad(relative, (1, 0))
        shifted = padded.reshape(1, self.heads, -1, t)[:, :, 1:, :]
        scores = content + shifted.reshape(1, self.heads, t, -1)[:, :, :, :t]
        return attention.forward_attention(v, scores / (attention.d_k ** 0.5), None)


class LipReader(nn.Module):
    """One unpadded clip of grayscale pixels in [0,255] -> unnormalized CTC logits."""

    def __init__(self, video, adapter):
        super().__init__()
        # A 5-frame temporal kernel is a 2D convolution over five stacked
        # channels. This keeps image tensors rank four throughout the frontend.
        stem = video.frontend.frontend3D
        conv = nn.utils.fuse_conv_bn_eval(stem[0], stem[1])
        self.register_buffer("kernel", conv.weight.squeeze(1))
        self.register_buffer("bias", conv.bias)
        self.register_buffer("padding", torch.zeros(2, 1, 88, 88))
        self.trunk = video.frontend.trunk
        self.projection = video.proj_encoder
        if adapter is not None:
            self.projection.weight.add_(adapter.up.weight @ adapter.down.weight)
        self.layers = video.encoder.encoders
        embedding = video.encoder.embed[0]
        self.scale = embedding.xscale
        center = embedding.pe.shape[1] // 2
        positions = embedding.pe[:, center - MAX_T + 1:center + MAX_T]
        for layer in self.layers:
            layer.self_attn = RelativeAttention(layer.self_attn, positions)
        self.norm = video.encoder.after_norm
        self.ctc = video.ctc.ctc_lo

    def forward(self, frames):
        clip = (frames.transpose(0, 1) / 255.0 - 0.421) / 0.165
        pad = torch.cat((self.padding, clip, self.padding), dim=0)
        x = torch.cat((pad[:-4], pad[1:-3], pad[2:-2], pad[3:-1], pad[4:]), dim=1)
        x = F.conv2d(x, self.kernel, self.bias, stride=2, padding=3)
        x = F.max_pool2d(F.silu(x), 3, stride=2, padding=1)
        x = self.projection(self.trunk(x).unsqueeze(0)) * self.scale
        for layer in self.layers:
            # All relative positions have already been projected per layer.
            (x, _), _ = layer((x, x), None)
        memory = self.norm(x)
        return self.ctc(memory), memory


def verify(model, examples):
    for frames, expected in examples:
        start = perf_counter()
        actual = model.predict({"frames": frames.numpy()})["logits"]
        elapsed = perf_counter() - start
        assert actual.shape == expected.shape and np.isfinite(actual).all()
        agreement = (actual.argmax(-1) == expected.argmax(-1)).mean()
        error = np.abs(actual - expected).mean()
        print(f"{frames.shape[1]} frames: {elapsed:.3f}s, mean absolute logit error "
              f"{error:.5f}, frame argmax agreement {agreement:.1%}")
        if agreement < 0.9 or error > 0.25:
            raise RuntimeError("Core ML logits diverged from PyTorch")


@torch.no_grad()
def export(speaker, verify_samples):
    torch.set_num_threads(4)
    recognizer = Recognizer(training=True)
    adapter = recognizer.adapter_for(speaker) if speaker else None
    print("Folding speaker adapter." if adapter else "Using base model.")
    tokens = recognizer.tokens
    examples = []
    if verify_samples:
        for i, (_, clip) in enumerate(load_samples(speaker)):
            if i % 4 != 3:
                continue
            encoded = recognizer.encode(recognizer.features(clip), adapter)
            logits = recognizer.video.ctc.ctc_lo(encoded).numpy()
            frames = torch.frombuffer(bytearray(clip), dtype=torch.uint8).view(1, -1, 88, 88)
            examples.append((frames.float(), logits))
    reader = LipReader(recognizer.video, adapter).eval()
    del recognizer
    gc.collect()
    print("Tracing visual model.")
    from torch.jit._trace import trace
    traced = trace(reader, torch.zeros(1, 25, 88, 88), check_trace=False)
    for frames, expected in examples[:2]:
        np.testing.assert_allclose(traced(frames)[0].numpy(), expected, atol=0.002, rtol=0.001)
    print("Converting.")
    model = ct.convert(
        traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        inputs=[ct.TensorType(name="frames", dtype=np.float32,
                              shape=(1, ct.RangeDim(MIN_T, MAX_T, default=75), 88, 88))],
        outputs=[ct.TensorType(name="logits", dtype=np.float32),
                 ct.TensorType(name="memory", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.CPU_AND_GPU, skip_model_load=not verify_samples,
    )
    if verify_samples:
        verify(model, examples)
    model.save(str(MODELS / "LipReader.mlpackage"))
    (MODELS / "tokens.json").write_text(json.dumps(tokens, ensure_ascii=False))
    print(f"Saved LipReader.mlpackage and {len(tokens)} tokens.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--speaker", default="parker", help="Use an empty string to export stock.")
    parser.add_argument("--verify", action="store_true", help="Compare six held-out clips locally.")
    args = parser.parse_args()
    os.environ.setdefault("LIPSYNC_MODEL", str(MODELS / "vsr_trlrs2lrs3vox2avsp_base.pth"))
    export(args.speaker, args.verify)
