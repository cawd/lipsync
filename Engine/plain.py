"""The FLARE Large attention decoder, without Qwen or the speech adapter.

Matches Reference/server/flare_eval.py. Decode one token at a time, reordering
the per-layer attention caches whenever a beam branches.
"""
import json
import math
from pathlib import Path

import mlx.core as mx
import numpy as np


class Plain:
    def __init__(self, path: Path):
        self.pieces = json.loads(path.with_name("pieces.json").read_text(encoding="utf-8"))
        if len(self.pieces) != 1000 or self.pieces[:4] != ["<s>", "<pad>", "</s>", "<unk>"]:
            raise ValueError("Expected the FLARE 1,000-piece vocabulary")
        self.w = {k.removeprefix("decoder."): v for k, v in mx.load(str(path)).items()
                  if k.startswith("decoder.")}
        self.table = self.w["embed_tokens.weight"]
        if self.table.shape != (len(self.pieces), 768):
            raise ValueError("Incompatible FLARE decoder weights")
        half = self.table.shape[-1] // 2
        frequency = mx.exp(mx.arange(half, dtype=mx.float32) * (-math.log(10000) / (half - 1)))
        angle = mx.arange(2, 130, dtype=mx.float32)[:, None] * frequency[None, :]
        self.positions = mx.concatenate([mx.sin(angle), mx.cos(angle)], axis=1).astype(self.table.dtype)
        mx.eval(self.w, self.positions)

    def _linear(self, x, key):
        y = x @ self.w[key + ".weight"].T
        bias = self.w.get(key + ".bias")
        return y if bias is None else y + bias

    def _norm(self, x, key):
        return mx.fast.layer_norm(x, self.w[key + ".weight"], self.w[key + ".bias"], 1e-5)

    def _heads(self, x, key):
        return self._linear(x, key).reshape(x.shape[0], x.shape[1], 4, -1).transpose(0, 2, 1, 3)

    def _kv(self, x, key):
        return self._heads(x, key + ".k_proj"), self._heads(x, key + ".v_proj")

    def _step(self, tokens, step, context, cache):
        x = self.table[mx.array(tokens)][:, None, :] + self.positions[step]
        for i, memory in enumerate(context):
            layer = f"layers.{i}."
            for attention in ("self_attn", "encoder_attn"):
                name = layer + attention
                z = self._norm(x, name + "_layer_norm")
                q = self._heads(z, name + ".q_proj")
                if attention == "self_attn":
                    k, v = self._kv(z, name)
                    if step:
                        old_k, old_v = cache[i]
                        k = mx.concatenate([old_k, k], axis=2)
                        v = mx.concatenate([old_v, v], axis=2)
                    cache[i] = (k, v)
                else:
                    k, v = memory
                # The one-token query sees the entire prefix. Cross-attention
                # shares the same visual memory across all active hypotheses.
                scores = (q * (q.shape[-1] ** -0.5)) @ k.swapaxes(-2, -1)
                y = mx.softmax(scores, axis=-1, precise=True) @ v
                x = x + self._linear(y.reshape(x.shape), name + ".out_proj")
            z = self._norm(x, layer + "final_layer_norm")
            x = x + self._linear(mx.maximum(self._linear(z, layer + "fc1"), 0), layer + "fc2")
        logits = (self._norm(x[:, 0], "layer_norm") @ self.table.T).astype(mx.float32)
        return logits - mx.logsumexp(logits, axis=-1, keepdims=True)

    def decode(self, features, beam=6) -> str:
        best = self.candidates(features, beam)
        return best[0][0] if best else ""

    def candidates(self, features, beam=6) -> list[tuple[str, float]]:
        """Only completed phrases, best first, with mean log probabilities."""
        if type(beam) is not int or not 1 <= beam <= 64:
            raise ValueError("Expected a beam width between 1 and 64")
        if features.ndim != 2 or features.shape[1] != 768 or not features.shape[0]:
            raise ValueError("Expected visual features of shape [T, 768]")
        memory = features.astype(self.table.dtype)[None, :, :]
        context = [self._kv(memory, f"layers.{i}.encoder_attn") for i in range(6)]
        cache = [None] * 6
        # Fairseq uses </s> (2) as the start symbol too.
        paths, totals, finished = [[2]], np.zeros(1, dtype=np.float32), []
        for step in range(min(128, features.shape[0] + 5)):
            logp = self._step([p[-1] for p in paths], step, context, cache)
            scores = np.asarray(logp) + totals[:, None]
            scores[:, :3 if step == 0 else 2] = -np.inf
            order = np.argsort(-scores.ravel(), kind="stable")[:2 * beam]
            parents, pieces = np.divmod(order, len(self.pieces))
            for rank in np.flatnonzero(pieces[:beam] == 2):
                parent = parents[rank]
                text = "".join(self.pieces[i] for i in paths[parent][1:]).replace("▁", " ").strip()
                if text:
                    finished.append((float(scores[parent, 2]) / (step + 1), text))
            if len(finished) >= beam:
                break
            keep = np.flatnonzero(pieces != 2)[:beam]
            parents, pieces = parents[keep], pieces[keep]
            totals = scores[parents, pieces]
            paths = [paths[p] + [int(w)] for p, w in zip(parents, pieces)]
            indices = mx.array(parents.astype(np.int32))
            cache = [(k[indices], v[indices]) for k, v in cache]
        return [(text, score) for score, text in sorted(finished, reverse=True)[:beam]]
