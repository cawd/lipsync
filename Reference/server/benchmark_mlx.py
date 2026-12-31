"""Compare warmed MLX and Core ML visual inference on an Apple silicon Mac.

From server/, after installing requirements-model.txt and exporting LipReader
with export_coreml.py for the same checkpoint and speaker:

    uv pip install coremltools mlx==0.33.0
    .venv/bin/python benchmark_mlx.py --verify
    .venv/bin/python benchmark_mlx.py --sample clip.gray --frames 75 --verify

A .gray sample is a raw sequence of 88 x 88 grayscale frames. Without --sample
the first held-out calibration clip is timed. --verify checks all six held-out
clips too. Only aggregate metrics are printed. Inputs and models stay local.
Timings include FLOAT32 NumPy input and output, exclude model load and warmup,
and cover the visual network only. They do not measure iPhone or beam latency.
"""

import argparse
import gc
import os
from pathlib import Path
from time import perf_counter

import coremltools as ct
import mlx.core as mx
import mlx.nn as nn
import numpy as np
import torch

from avsr import Recognizer
from export_coreml import LipReader, MAX_T, MODELS
from samples import FRAME_BYTES, speaker_dir, validate_frames


def weight(tensor):
    return mx.array(tensor.detach().contiguous().numpy(), dtype=mx.float16)


def linear(layer):
    w = weight(layer.weight.flatten(1))
    b = weight(layer.bias)
    return lambda x: mx.addmm(b, x, w.T)


def norm(layer):
    w, b, eps = weight(layer.weight), weight(layer.bias), layer.eps
    return lambda x: mx.fast.layer_norm(x, w, b, eps)


def convolution(kernel, bias, stride, padding):
    w = weight(kernel.permute(0, 2, 3, 1))
    b = weight(bias)
    return lambda x: mx.conv2d(x, w, stride=stride, padding=padding) + b


def fused_conv(conv, batch_norm):
    fused = torch.nn.utils.fuse_conv_bn_eval(conv, batch_norm)
    return convolution(fused.weight, fused.bias, fused.stride[0], fused.padding[0])


def residual_block(block):
    first = fused_conv(block.conv1, block.bn1)
    second = fused_conv(block.conv2, block.bn2)
    skip = fused_conv(*block.downsample) if block.downsample else lambda x: x
    return lambda x: nn.silu(second(nn.silu(first(x))) + skip(x))


def feed_forward(layer_norm, ff):
    normalize, up, down = norm(layer_norm), linear(ff.w_1), linear(ff.w_2)
    return lambda x: x + 0.5 * down(nn.relu(up(normalize(x))))


def temporal_conv(layer):
    conv = layer.conv_module
    normalize = norm(layer.norm_conv)
    first, second = linear(conv.pointwise_cov1), linear(conv.pointwise_cov2)
    depthwise = torch.nn.utils.fuse_conv_bn_eval(conv.depthwise_conv, conv.norm)
    kernel = weight(depthwise.weight.transpose(1, 2))
    bias = weight(depthwise.bias)

    def apply(x):
        value, gate = mx.split(first(normalize(x)), 2, axis=-1)
        temporal = mx.conv1d((value * mx.sigmoid(gate))[None], kernel,
                             padding=kernel.shape[1] // 2, groups=kernel.shape[0])
        return x + second(nn.silu(temporal[0] + bias))

    return apply


def attention(layer):
    normalize = norm(layer.norm_mha)
    attn = layer.self_attn.attention
    heads, width = attn.h, attn.d_k
    qkv = (attn.linear_q, attn.linear_k, attn.linear_v)
    w = weight(torch.cat([proj.weight for proj in qkv]))
    b = weight(torch.cat([proj.bias for proj in qkv]))
    out = linear(attn.linear_out)
    u, v = weight(attn.pos_bias_u[:, None, :]), weight(attn.pos_bias_v[:, None, :])
    positions = weight(layer.self_attn.positions[0])

    def apply(x):
        t = x.shape[0]
        projected = mx.addmm(b, normalize(x), w.T).reshape(t, 3, heads, width).transpose(1, 2, 0, 3)
        query, key, value = projected[0], projected[1], projected[2]
        rel = (query + v) @ positions[:, :, MAX_T - t:MAX_T + t - 1]
        # ESPnet's relative shift selects column t-1-i+j for query i and key j.
        shifted = mx.as_strided(rel, shape=(heads, t, t), offset=t - 1,
                                strides=(t * (2 * t - 1), 2 * t - 2, 1))
        scale = width ** -0.5
        result = mx.fast.scaled_dot_product_attention(
            (query + u)[None], key[None], value[None], scale=scale, mask=shifted[None] * scale,
        )
        return x + out(result[0].transpose(1, 0, 2).reshape(t, -1))

    return apply


def mlx_reader(reader):
    """Translate the folded evaluation network to NHWC MLX operations."""
    stem = convolution(reader.kernel, reader.bias, 2, 3)
    pool = nn.MaxPool2d(3, stride=2, padding=1)
    trunk = [residual_block(block) for stage in (reader.trunk.layer1, reader.trunk.layer2,
                                                reader.trunk.layer3, reader.trunk.layer4)
             for block in stage]
    project, scale = linear(reader.projection), reader.scale
    encoder = []
    for layer in reader.layers:
        encoder.extend([
            feed_forward(layer.norm_ff_macaron, layer.feed_forward_macaron),
            attention(layer), temporal_conv(layer),
            feed_forward(layer.norm_ff, layer.feed_forward), norm(layer.norm_final),
        ])
    normalize, ctc = norm(reader.norm), linear(reader.ctc)

    @mx.compile
    def forward(frames):
        t = frames.shape[1]
        x = ((frames[0] / 255 - 0.421) / 0.165).astype(mx.float16)
        x = mx.pad(x, [(2, 2), (0, 0), (0, 0)])
        x = mx.stack([x[i:i + t] for i in range(5)], axis=-1)
        x = pool(nn.silu(stem(x)))
        for block in trunk:
            x = block(x)
        x = project(mx.mean(x.astype(mx.float32), axis=(1, 2)).astype(mx.float16)) * scale
        for layer in encoder:
            x = layer(x)
        memory = normalize(x)
        return ctc(memory)[None].astype(mx.float32), memory[None].astype(mx.float32)

    def predict(frames):
        logits, memory = forward(mx.array(frames))
        mx.eval(logits, memory)  # Include GPU execution, not just lazy graph construction.
        return {"logits": np.array(logits), "memory": np.array(memory)}

    return predict


def reference(recognizer, adapter, data):
    validate_frames(data)
    frames = np.frombuffer(data, np.uint8).reshape(1, -1, 88, 88).astype(np.float32)
    memory = recognizer.encode(recognizer.features(data), adapter)
    logits = recognizer.video.ctc.ctc_lo(memory)
    return frames, logits.numpy(), memory.numpy()


def compare(prediction, example):
    _, logits, memory = example
    for key, expected in (("logits", logits), ("memory", memory)):
        value = prediction[key]
        if value.shape != expected.shape or not np.isfinite(value).all():
            raise ValueError(f"Invalid {key} output. Check the model export.")
    matches = np.count_nonzero(prediction["logits"].argmax(-1) == logits.argmax(-1))
    error = np.abs(prediction["logits"] - logits).mean()
    memory_error = np.abs(prediction["memory"] - memory).mean()
    return np.array([matches, logits.shape[1], error * logits.shape[1], memory_error * logits.shape[1]])


def report(label, metrics):
    matches, count, error, memory_error = metrics
    print(f"  {label}: frame agreement {int(matches)}/{int(count)}, "
          f"logit MAE {error/count:.5f}, encoder MAE {memory_error/count:.5f}")
    return matches / count >= 0.9 and error / count <= 0.25


def benchmark(name, predict, sample, heldouts, runs):
    frames = sample[0]
    for _ in range(3):
        predict(frames)
    times = []
    for _ in range(runs):
        start = perf_counter()
        result = predict(frames)
        times.append(1000 * (perf_counter() - start))
    print(f"{name}: median {np.median(times):.2f} ms, p90 {np.percentile(times, 90):.2f} ms")
    passed = report("timed sample", compare(result, sample))
    # Release the NumPy views before Core ML rebinds its outputs for a new clip length.
    del result
    if heldouts:
        scores = []
        previous = frames.shape[1]
        for case in heldouts:
            length = case[0].shape[1]
            try:
                scores.append(compare(predict(case[0]), case))
            except RuntimeError as error:
                raise RuntimeError(f"failed when changing from {previous} to {length} frames: {error}") from error
            previous = length
        passed &= report("six held-out clips", np.sum(scores, axis=0))
    return passed


@torch.no_grad()
def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sample", type=Path, help="Raw 88x88 grayscale file to time.")
    parser.add_argument("--frames", type=int, help="Use this many leading frames.")
    parser.add_argument("--speaker", default="parker", help="Use an empty string for stock weights.")
    parser.add_argument("--verify", action="store_true", help="Also check all six held-out clips.")
    parser.add_argument("--runs", type=int, default=10)
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    if not args.speaker and (not args.sample or args.verify):
        parser.error("Supply --sample and omit --verify for stock weights.")

    def heldout(index):
        return (speaker_dir(args.speaker) / f"{index:02}.clip").read_bytes().split(b"\n", 1)[1]

    data = args.sample.read_bytes() if args.sample else heldout(3)
    if args.frames is not None:
        if not 5 <= args.frames <= MAX_T or args.frames * FRAME_BYTES > len(data):
            parser.error("Choose 5–375 frames within the sample.")
        data = data[:args.frames * FRAME_BYTES]
    validate_frames(data)
    os.environ.setdefault("LIPSYNC_MODEL", str(MODELS / "vsr_trlrs2lrs3vox2avsp_base.pth"))
    torch.set_num_threads(4)
    recognizer = Recognizer(training=True)
    adapter = recognizer.adapter_for(args.speaker) if args.speaker else None
    print(f"{mx.device_info()['device_name']}, {len(data)//FRAME_BYTES} frames, "
          f"adapter {'folded' if adapter else 'off'}, 3 warmups, {args.runs} timed runs")
    sample = reference(recognizer, adapter, data)
    heldouts = [reference(recognizer, adapter, heldout(i)) for i in range(3, 24, 4)] if args.verify else []
    predict = mlx_reader(LipReader(recognizer.video, adapter).eval())
    del recognizer, adapter
    gc.collect()

    passed = benchmark("MLX GPU FP16", predict, sample, heldouts, args.runs)
    del predict
    gc.collect()
    mx.clear_cache()
    for units in (ct.ComputeUnit.CPU_AND_GPU, ct.ComputeUnit.CPU_AND_NE):
        model = None
        try:
            model = ct.models.MLModel(str(MODELS / "LipReader.mlpackage"), compute_units=units)
            passed &= benchmark(f"Core ML {units.name}", lambda x: model.predict({"frames": x}),
                                sample, heldouts, args.runs)
        except RuntimeError as error:
            # Some Core ML device configurations accept the default length but
            # fail on variable-length clips. Don't report their fixed cost as a win.
            print(f"Core ML {units.name} unavailable for this workload: {error}")
            passed = False
        finally:
            del model
    if not passed:
        raise SystemExit("One or more backends failed inference or parity checks. See metrics above.")


if __name__ == "__main__":
    main()
