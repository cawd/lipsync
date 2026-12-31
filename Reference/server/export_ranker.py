"""Export the Auto-AVSR attention decoder. Run .venv/bin/python export_ranker.py --verify."""

import argparse
import gc
import os
from pathlib import Path
from time import perf_counter

import coremltools as ct
import numpy as np
import torch
from torch import nn

from avsr import Recognizer
from samples import load_samples

MODELS = Path(__file__).resolve().parent / "models"
BEAMS, WIDTH, MAX_HISTORY = 6, 768, 96


def attention(layer, query, source, mask=None):
    # Compute the six beams' cross-attention keys and values only once. Merge
    # the queries into one sequence to avoid dynamic batched broadcast in Core ML.
    def heads(x, batch):
        return x.reshape(batch, -1, layer.h, layer.d_k).transpose(1, 2)

    batch = 1 if mask is None else BEAMS
    q = heads(layer.linear_q(query), batch)
    k = heads(layer.linear_k(source), batch)
    v = heads(layer.linear_v(source), batch)
    scores = q @ k.transpose(-2, -1) / (layer.d_k ** 0.5)
    if mask is not None:
        scores = scores + mask
    context = torch.softmax(scores, dim=-1) @ v
    return layer.linear_out(context.transpose(1, 2).reshape(BEAMS, -1, WIDTH))


class LipRanker(nn.Module):
    def __init__(self, decoder):
        super().__init__()
        self.embedding = decoder.embed[0]
        self.scale = decoder.embed[1].xscale
        self.register_buffer("positions", decoder.embed[1].pe[:, :MAX_HISTORY].contiguous())
        self.register_buffer("mask", torch.full((MAX_HISTORY, MAX_HISTORY), -10000.).triu(1))
        self.layers = decoder.decoders
        self.norm = decoder.after_norm
        self.output = decoder.output_layer

    def forward(self, memory, history):
        size = history.size(1)
        x = self.embedding(history) * self.scale + self.positions[:, :size]
        mask = self.mask[:size, :size]
        for layer in self.layers:
            normalized = layer.norm1(x)
            x = x + attention(layer.self_attn, normalized, normalized, mask)
            x = x + attention(layer.src_attn, layer.norm2(x), memory)
            x = x + layer.feed_forward(layer.norm3(x))
        return self.output(self.norm(x[:, -1, :]))


def verification_inputs(recognizer, speaker):
    decoder = recognizer.video.decoder
    adapter = recognizer.adapter_for(speaker)
    generator = torch.Generator().manual_seed(17)

    def example(memory, size, tokens=None):
        history = torch.randint(1, decoder.output_layer.out_features - 1, (BEAMS, size),
                                generator=generator, dtype=torch.int32)
        history[:, 0] = recognizer.video.sos
        if tokens is not None:
            n = min(len(tokens), size - 1)
            history[:, 1:n+1] = tokens[:n]
            if n:
                history[1:, n] = torch.randint(1, recognizer.video.sos, (BEAMS-1,), generator=generator)
        mask = torch.ones(size, size, dtype=torch.bool).tril().unsqueeze(0)
        reference = decoder(history.long(), mask, memory.expand(BEAMS, -1, -1), None)[0][:, -1, :]
        return memory, history, reference.numpy()

    for i, (phrase, clip) in enumerate(load_samples(speaker)):
        if i % 4 == 3:
            memory = recognizer.encode(recognizer.features(clip), adapter)
            yield example(memory, 1 + i // 4, recognizer.labels(phrase))
    for length, size in [(5, 1), (375, MAX_HISTORY)]:
        yield example(torch.randn(1, length, WIDTH, generator=generator), size)


def verify(model, examples):
    for memory, history, expected in examples:
        inputs = {"memory": memory.numpy(), "history": history.numpy()}
        start = perf_counter()
        actual = model.predict(inputs)["nextLogits"]
        elapsed = perf_counter() - start
        start = perf_counter()
        model.predict(inputs)
        warm = perf_counter() - start
        if actual.shape != expected.shape or not np.isfinite(actual).all():
            raise RuntimeError(f"Expected {expected.shape}, got {actual.shape}, "
                               f"nonfinite logits: {(~np.isfinite(actual)).sum()}")
        agreement = (actual.argmax(-1) == expected.argmax(-1)).mean()
        error = np.abs(actual - expected).mean()
        print(f"T={memory.size(1)}, S={history.size(1)}: {1000*elapsed:.1f} ms "
              f"({1000*warm:.1f} ms warm), MAE {error:.5f}, argmax agreement {agreement:.1%}")
        if error > 0.15 or agreement < 0.8:
            raise RuntimeError("Core ML ranker diverged from PyTorch")


@torch.no_grad()
def export(speaker, verify_samples):
    torch.set_num_threads(4)
    recognizer = Recognizer(training=True)
    examples = list(verification_inputs(recognizer, speaker)) if verify_samples else []
    ranker = LipRanker(recognizer.video.decoder).eval()
    del recognizer
    gc.collect()
    from torch.jit._trace import trace
    traced = trace(ranker, (torch.zeros(1, 75, WIDTH), torch.ones(BEAMS, 8, dtype=torch.int32)),
                   check_trace=False)
    for memory, history, expected in examples:
        np.testing.assert_allclose(traced(memory, history).numpy(), expected, atol=0.002, rtol=0.001)
    model = ct.convert(
        traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        inputs=[ct.TensorType(name="memory", dtype=np.float32,
                              shape=(1, ct.RangeDim(5, 375, default=75), WIDTH)),
                ct.TensorType(name="history", dtype=np.int32,
                              shape=(BEAMS, ct.RangeDim(1, MAX_HISTORY, default=8)))],
        outputs=[ct.TensorType(name="nextLogits", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16, compute_units=ct.ComputeUnit.CPU_AND_GPU,
        skip_model_load=not verify_samples,
    )
    if verify_samples:
        verify(model, examples)
    MODELS.mkdir(exist_ok=True)
    model.save(str(MODELS / "LipRanker.mlpackage"))
    print("Saved LipRanker.mlpackage.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--speaker", default="parker", help="Speaker for local verification only.")
    parser.add_argument("--verify", action="store_true", help="Compare held-out and boundary shapes locally.")
    args = parser.parse_args()
    os.environ.setdefault("LIPSYNC_MODEL", str(MODELS / "vsr_trlrs2lrs3vox2avsp_base.pth"))
    export(args.speaker, args.verify)
