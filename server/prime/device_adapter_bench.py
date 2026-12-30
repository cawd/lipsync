"""Gradient-only Mac probe using random Auto-AVSR weights and synthetic features.

From server/, run each device in a fresh process for separate memory figures.
    .venv/bin/python -B prime/device_adapter_bench.py cpu
    PYTORCH_ENABLE_MPS_FALLBACK=0 .venv/bin/python -B prime/device_adapter_bench.py mps
    PYTORCH_ENABLE_MPS_FALLBACK=0 .venv/bin/python -B prime/device_adapter_bench.py parity
    .venv/bin/python -B prime/device_adapter_bench.py mlx

MLX checks in-memory export and inference only. No checkpoints, tokenizer,
clips, output files, optimizer steps or app calls.
"""
import argparse
from contextlib import ExitStack
import json
import os
import resource
import statistics
import sys
import time

import torch

if __package__:
    from . import finetune
else:
    import finetune
from avsr import E2E, ProjectionAdapter


def sync(device):
    if device == "mps":
        torch.mps.synchronize()


def factors(video, device, attention):
    torch.manual_seed(42)
    layers = [(video.proj_encoder, 16)]
    if attention:
        for block in video.encoder.encoders:
            layers.extend([(block.self_attn.linear_q, 4), (block.self_attn.linear_v, 4)])
    deltas = [ProjectionAdapter(layer, rank=rank).to(device) for layer, rank in layers]
    return [(layer, delta) for (layer, _), delta in zip(layers, deltas, strict=True)]


def attach(hooks, pairs):
    for layer, delta in pairs:
        hooks.enter_context(layer.register_forward_hook(
            lambda _m, args, out, d=delta: out + d(args[0])))


def backward(video, sample, params):
    for p in params:
        p.grad = None
    loss = finetune.joint_loss(video, [sample])
    loss.backward()
    norm = torch.nn.utils.clip_grad_norm_(params, 1., error_if_nonfinite=True)
    return loss.detach(), norm


def check_shapes(video):
    """Include per-shape setup cost and compare nonzero factor gradients."""
    cases = [(torch.randn(t, 512), torch.arange(1, n+1))
             for t, n in ((36, 9), (51, 13), (72, 10), (93, 14))]
    pairs = factors(video, "cpu", True)
    with torch.no_grad():
        for _, delta in pairs:
            delta.up.weight.normal_(std=.002)
    reference = []
    for device in ("cpu", "mps"):
        video.to(device)
        params = [p for _, d in pairs for p in d.to(device).parameters()]
        with ExitStack() as hooks:
            attach(hooks, pairs)
            for i, (x, y) in enumerate(cases):
                sample = x.to(device), y.to(device)
                sync(device)
                start = time.perf_counter()
                loss, _ = backward(video, sample, params)
                sync(device)
                ms = round(1000 * (time.perf_counter() - start), 2)
                if not all(p.grad is not None and p.grad.norm().item() > 0 for p in params):
                    raise RuntimeError("Missing factor gradient")
                grads = torch.cat([p.grad.cpu().flatten() for p in params])
                stats = dict(device=device, frames=len(x), labels=len(y), ms=ms, loss=loss.item())
                if device == "cpu":
                    reference.append(grads)
                else:
                    ref = reference[i]
                    stats["relative_l2"] = ((ref - grads).norm() / ref.norm()).item()
                print(json.dumps(stats), flush=True)


def probe(video, sample, device, attention, repeats):
    pairs = factors(video, device, attention)
    deltas = [d for _, d in pairs]
    params = [p for d in deltas for p in d.parameters()]
    with ExitStack() as hooks:
        attach(hooks, pairs)
        loss, norm = backward(video, sample, params)
        # Zero-initialized up factors block the first gradient to the downs.
        up = torch.stack([d.up.weight.grad.norm() for d in deltas]).cpu()
        down = torch.stack([d.down.weight.grad.norm() for d in deltas]).cpu()
        if not (torch.isfinite(loss) and (up > 0).all() and (down == 0).all()):
            raise RuntimeError("Invalid zero-start factor gradients")
        if any(p.requires_grad or p.grad is not None for p in video.parameters()):
            raise RuntimeError("Base gradients escaped the freeze")
        timings = []
        sync(device)
        for _ in range(repeats):
            start = time.perf_counter()
            backward(video, sample, params)
            sync(device)
            timings.append(round(1000 * (time.perf_counter() - start), 2))
    return dict(arm="attention" if attention else "projection", parameters=sum(p.numel() for p in params),
                first_loss=loss.item(), raw_norm=norm.item(), active_up=len(up),
                ms=timings, median_ms=statistics.median(timings))


@torch.no_grad()
def check_mlx(video, frames):
    import mlx.core as mx
    import numpy as np
    from benchmark_quantization import compress, reader
    from export_mlx import LipReader, visual_weights

    pixels = torch.randint(256, (frames, 88, 88), dtype=torch.uint8)
    features = video.frontend((pixels[None, :, None].float() / 255 - .421) / .165)

    def logits():
        encoded = video.encoder(video.proj_encoder(features), None)[0]
        return video.ctc.ctc_lo(encoded)[0]

    pairs = factors(video, "cpu", True)
    with ExitStack() as hooks:
        for _, d in pairs:
            d.up.weight.normal_(std=.002)  # Nonzero synthetic factors, no fitting.
        attach(hooks, pairs)
        hooked = logits()
    for layer, d in pairs:
        layer.weight.add_(d.up.weight @ d.down.weight)
    folded = logits()
    torch.testing.assert_close(folded, hooked, rtol=1e-5, atol=1e-5)
    weights = visual_weights(LipReader(video, adapter=None).eval())
    packed = compress(weights, 6)
    if packed["projection.weight"].dtype != mx.float16:
        raise RuntimeError("The projection must remain FP16")
    for i, layer in enumerate(video.encoder.encoders):
        name = f"layers.{i}.qkv"
        attn = layer.self_attn.attention
        for offset, source in enumerate((attn.linear_q, attn.linear_k, attn.linear_v)):
            section = slice(offset * 768, (offset + 1) * 768)
            separate = compress({name + ".weight": mx.array(source.weight.half().numpy())}, 6)
            if not all(mx.array_equal(packed[key][section], v).item() for key, v in separate.items()):
                raise RuntimeError("Packing individual rows diverged from fused QKV")
    fp16 = reader(weights, 16)(pixels.numpy())[0]
    quant = reader(packed, 6)(pixels.numpy())[0]
    if not np.isfinite(fp16).all() or not np.isfinite(quant).all():
        raise RuntimeError("Non-finite MLX outputs")
    return dict(mlx=mx.__version__, frames=frames, packed_slices=36,
                folded_max=(hooked-folded).abs().max().item(),
                mlx16_vs_torch_mae=float(np.abs(fp16-folded.numpy()).mean()),
                mlx6_vs_mlx16_mae=float(np.abs(quant-fp16).mean()))


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("device", choices=("cpu", "mps", "parity", "mlx"))
    cli.add_argument("--frames", type=int, default=72)
    cli.add_argument("--repeats", type=int, default=3)
    cli.add_argument("--threads", type=int, choices=range(1, 9), default=4)
    args = cli.parse_args()
    if not (10 <= args.frames <= 375 and 1 <= args.repeats <= 10):
        cli.error("Use 10–375 frames and 1–10 repetitions")
    device = args.device
    if device in ("mps", "parity") and (os.getenv("PYTORCH_ENABLE_MPS_FALLBACK", "0") != "0"
                                        or not torch.backends.mps.is_available()):
        cli.error("Use an available MPS backend with automatic fallback disabled")
    torch.set_num_threads(args.threads)
    torch.set_num_interop_threads(1)
    torch.manual_seed(123)
    video = E2E(5049, "video").requires_grad_(False).eval()
    if device == "parity":
        check_shapes(video)
        return
    if device == "mlx":
        print(json.dumps(check_mlx(video, args.frames)))
        return
    video.to(device)
    sample = torch.randn(args.frames, 512).to(device), torch.arange(1, 11).to(device)
    print(json.dumps(dict(torch=torch.__version__, device=device, frames=args.frames, threads=args.threads,
                          frozen_parameters=sum(p.numel() for p in video.parameters()))), flush=True)
    for attention in (False, True):
        result = probe(video, sample, device, attention, args.repeats)
        if sys.platform == "darwin":
            result["process_peak_mib"] = round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 2**20)
        if device == "mps":
            result["mps_driver_mib"] = round(torch.mps.driver_allocated_memory() / 2**20)
        print(json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
