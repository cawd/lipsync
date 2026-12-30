"""Export an affine-quantized MLX visual reader or compare against FP16.

From server/, with the model dependencies and mlx installed:
    .venv/bin/python benchmark_quantization.py --speaker parker
    .venv/bin/python benchmark_quantization.py --export models/MacReader.safetensors --bits 6

Export reads only the original FP16 LipReader.safetensors. Benchmark mode uses
six held-out clips from the same speaker and writes only temporary weights.
It reports aggregate errors using the Mac joint beam, with the
MLX CTC logits and encoder states as inputs. Latencies cover visual inference
and array conversion on this Mac, excluding beam search and compilation.
"""

import argparse
import gc
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from time import perf_counter

import mlx.core as mx
import mlx.nn as nn
import numpy as np

MODELS = Path(__file__).resolve().parent / "models"
GROUP = 64


def compress(weights, bits):
    result = {}
    for key, value in weights.items():
        # The speaker-specific projection remains independently replaceable.
        if value.ndim != 2 or not key.endswith(".weight") or key == "projection.weight":
            result[key] = value
            continue
        packed, scales, biases = mx.quantize(value, group_size=GROUP, bits=bits)
        name = key.removesuffix(".weight")
        result[key] = packed
        result[name + ".scales"] = scales
        result[name + ".biases"] = biases
    return result


def export(weights, destination, bits):
    """Write only a verified artifact, leaving any existing model intact on failure."""
    packed = compress(weights, bits)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=destination.parent) as tmp:
        pending = Path(tmp) / destination.name
        mx.save_safetensors(str(pending), packed)
        saved = mx.load(str(pending))
        if packed.keys() != saved.keys() or any(
            a.shape != saved[k].shape or a.dtype != saved[k].dtype or not mx.array_equal(a, saved[k]).item()
            for k, a in packed.items()
        ):
            raise ValueError("Quantized reader failed round-trip verification")
        pending.replace(destination)
    print(f"Verified {bits}-bit reader ({destination.stat().st_size:,} bytes) at {destination}")


def reader(weights, bits):
    """Run the exported tensors directly, matching MLXReader.swift's layouts."""
    pool = nn.MaxPool2d(3, stride=2, padding=1)

    def linear(x, key):
        w, b = weights[key + ".weight"], weights[key + ".bias"]
        if w.dtype == mx.uint32:
            return b + mx.quantized_matmul(
                x, w, weights[key + ".scales"], weights[key + ".biases"],
                transpose=True, group_size=GROUP, bits=bits,
            )
        return mx.addmm(b, x, w.T)

    def norm(x, key):
        return mx.fast.layer_norm(x, weights[key + ".weight"], weights[key + ".bias"], 1e-12)

    def conv(x, key, stride, pad):
        return mx.conv2d(x, weights[key + ".weight"], stride=stride, padding=pad) + weights[key + ".bias"]

    def ff(x, p, suffix):
        y = norm(x, p + "norm_ff" + suffix)
        name = p + "feed_forward" + suffix
        return x + 0.5 * linear(nn.relu(linear(y, name + ".w_1")), name + ".w_2")

    def attention(x, p):
        t = x.shape[0]
        qkv = linear(norm(x, p + "norm_mha"), p + "qkv").reshape(t, 3, 12, 64).transpose(1, 2, 0, 3)
        q, k, v = qkv[0], qkv[1], qkv[2]
        rel = (q + weights[p + "v"]) @ weights[p + "positions"][:, :, 375 - t:375 + t - 1]
        mask = mx.as_strided(rel, shape=(12, t, t), offset=t - 1,
                             strides=(t * (2 * t - 1), 2 * t - 2, 1))
        y = mx.fast.scaled_dot_product_attention(
            (q + weights[p + "u"])[None], k[None], v[None], scale=0.125, mask=mask[None] * 0.125,
        )
        return x + linear(y[0].transpose(1, 0, 2).reshape(t, 768), p + "out")

    @mx.compile
    def forward(frames):
        t = frames.shape[0]
        x = ((frames.astype(mx.float32) / 255 - 0.421) / 0.165).astype(mx.float16)
        x = mx.pad(x, [(2, 2), (0, 0), (0, 0)])
        x = mx.stack([x[i:i + t] for i in range(5)], axis=-1)
        x = pool(nn.silu(conv(x, "stem", 2, 3)))
        for i in range(8):
            p = f"trunk.{i}."
            skip = p + "skip.weight" in weights
            y = nn.silu(conv(x, p + "conv1", 2 if skip else 1, 1))
            x = nn.silu(conv(y, p + "conv2", 1, 1) + (conv(x, p + "skip", 2, 0) if skip else x))
        x = linear(x.astype(mx.float32).mean(axis=(1, 2)).astype(mx.float16), "projection") * 768**0.5
        for i in range(12):
            p = f"layers.{i}."
            x = attention(ff(x, p, "_macaron"), p)
            value, gate = mx.split(linear(norm(x, p + "norm_conv"), p + "pointwise1"), 2, axis=-1)
            y = mx.conv1d((value * mx.sigmoid(gate))[None], weights[p + "depthwise.weight"],
                          padding=15, groups=768)
            x = x + linear(nn.silu(y[0] + weights[p + "depthwise.bias"]), p + "pointwise2")
            x = norm(ff(x, p, ""), p + "norm_final")
        memory = norm(x, "norm")
        return linear(memory, "ctc").astype(mx.float32), memory.astype(mx.float32)

    def predict(frames):
        logits, memory = forward(mx.array(frames))
        mx.eval(logits, memory)
        return np.array(logits), np.array(memory)

    return predict


def heldout(speaker):
    from samples import speaker_dir, validate_frames

    for i in range(3, 24, 4):
        label, data = (speaker_dir(speaker) / f"{i:02}.clip").read_bytes().split(b"\n", 1)
        validate_frames(data)
        yield label.decode(), np.frombuffer(data, np.uint8).reshape(-1, 88, 88)


def decode(model, logits, memory):
    import torch

    # The default scorer recomputes CTC in FP32. Use the actual MLX output
    # instead, including any quantization error in the final CTC projection.
    scores = torch.from_numpy(logits).unsqueeze(0)
    with model.video.ctc.ctc_lo.register_forward_hook(lambda *_: scores):
        for hypothesis in model.beam(torch.from_numpy(memory)):
            ids = [i for i in hypothesis.yseq.tolist()[1:-1] if 0 < i < len(model.tokens) - 1]
            text = "".join(model.tokens[i] for i in ids).replace("▁", " ").strip()
            if text and "<unk>" not in text.casefold():
                return text
    return ""


def benchmark(path, bits, examples, model, runs, reference):
    from cleanup import words
    from train import word_errors

    predict = reader(mx.load(str(path)), bits)
    for _, frames in examples:
        predict(frames)
    timings, outputs = [], []
    for _ in range(runs):
        outputs = []
        for _, frames in examples:
            start = perf_counter()
            outputs.append(predict(frames))
            timings.append((perf_counter() - start) * 1000)
    if not all(np.isfinite(a).all() for pair in outputs for a in pair):
        raise ValueError("Non-finite output")
    raw = np.concatenate([pair[0] for pair in outputs])
    if reference is None:
        reference = raw
    matches = np.count_nonzero(reference.argmax(-1) == raw.argmax(-1))
    print(f"{bits:2d}-bit {path.stat().st_size:,} bytes, {np.median(timings):.1f} ms median, "
          f"frame agreement {matches}/{len(raw)}, logit MAE {np.abs(reference - raw).mean():.4f}", flush=True)
    errors = greedy = total = 0
    for (label, _), (logits, memory) in zip(examples, outputs):
        ids = logits.argmax(-1)
        pieces = (model.tokens[i] for i in ids[np.r_[True, ids[1:] != ids[:-1]]])
        preview = "".join(piece for piece in pieces if not piece.startswith("<")).replace("▁", " ")
        greedy += word_errors(label, preview)
        errors += word_errors(label, decode(model, logits, memory))
        total += len(words(label))
    print(f"  Joint WER {errors}/{total} ({errors/total:.1%}), greedy CTC {greedy}/{total}", flush=True)
    return reference


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--speaker", default="parker")
    parser.add_argument("--weights", type=Path, default=MODELS / "LipReader.safetensors")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--bits", type=int, choices=(4, 5, 6, 8),
                        help="Use one precision (defaults to 6 for export or all precisions for comparison).")
    parser.add_argument("--export", type=Path, help="Write this .safetensors file and skip all benchmarking.")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    weights = mx.load(str(args.weights))
    if any(w.dtype != mx.float16 for w in weights.values()) or "projection.weight" not in weights:
        parser.error("--weights must point to the original FP16 visual reader")
    if args.export:
        if args.export.suffix != ".safetensors" or args.export.resolve() == args.weights.resolve():
            parser.error("Choose a different output file with a .safetensors suffix")
        export(weights, args.export, args.bits or 6)
        return

    import torch
    from avsr import Recognizer

    examples = list(heldout(args.speaker))
    torch.set_num_threads(4)
    os.environ.setdefault("LIPSYNC_MODEL", str(MODELS / "vsr_trlrs2lrs3vox2avsp_base.pth"))
    model = Recognizer(training=True)
    print(mx.device_info()["device_name"], f"{len(examples)} clips, {args.runs} warm passes")
    with torch.inference_mode(), TemporaryDirectory() as tmp:
        reference = None
        for bits in ((16, args.bits) if args.bits else (16, 8, 6, 5, 4)):
            path = args.weights
            if bits != 16:
                path = Path(tmp) / f"reader-{bits}.safetensors"
                mx.save_safetensors(str(path), compress(weights, bits))
            reference = benchmark(path, bits, examples, model, args.runs, reference)
            gc.collect()
            mx.clear_cache()


if __name__ == "__main__":
    main()
