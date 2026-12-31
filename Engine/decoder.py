"""Offline FLARE-LLM decoding for one unpadded clip of visual encoder states.

Model contract: github.com/jxzhanggg/FLARE at 7c8f76c, Large stage 3.
"""

import json
import math
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
from mlx_lm.models.cache import make_prompt_cache
from mlx_lm.utils import load_model
from tokenizers import Tokenizer


_EOS = 151643
_PROMPT = "transcribe the video: "  # The trailing space is a separate Qwen token.


def _take(weights, key, shape, dtype):
    value = weights.pop(key, None)
    if value is None or value.shape != shape:
        raise ValueError(f"Expected FLARE tensor {key} with shape {shape}")
    return value.astype(dtype)


class _LoRA(nn.Module):
    """Keep the Qwen base quantized. FLARE uses rank 16 with alpha 32."""
    def __init__(self, base, weights, path, dtype):
        super().__init__()
        self.base = base
        out_size, in_size = base.weight.shape
        if isinstance(base, nn.QuantizedLinear):
            in_size *= 32 // base.bits
        key = "llm.base_model.model." + path
        self.a = _take(weights, key + ".lora_A.default.weight", (16, in_size), dtype)
        self.b = _take(weights, key + ".lora_B.default.weight", (out_size, 16), dtype)

    def __call__(self, x):
        return self.base(x) + 2.0 * ((x @ self.a.T) @ self.b.T)


def _attach(model, weights, dtype):
    for i, layer in enumerate(model.layers):
        for group, names in (("self_attn", ("q", "k", "v", "o")), ("mlp", ("gate", "up", "down"))):
            block = getattr(layer, group)
            for name in names:
                attr = name + "_proj"
                path = f"model.layers.{i}.{group}.{attr}"
                setattr(block, attr, _LoRA(getattr(block, attr), weights, path, dtype))
    model.lm_head = _LoRA(model.lm_head, weights, "lm_head", dtype)
    model.eval()


def _search(logits, advance, beam, limit, eos, *, with_score=False):
    """Shrink the beam on EOS and score completed paths by mean log probability."""
    paths = [[]]
    scores = [0.0]
    best_score, best = -math.inf, []
    for step in range(1, limit + 1):
        logp = nn.log_softmax(logits.astype(mx.float32) / 1.2, axis=-1)
        total = (logp + mx.array(scores)[:, None]).reshape(-1)
        # Transfer only the winning indices/scores to Python once per token.
        indices = (mx.argmax(total, keepdims=True) if beam == 1
                   else mx.argpartition(-total, beam - 1)[:beam])
        values = total[indices]
        mx.eval(indices, values)
        winners = sorted(zip(values.tolist(), indices.tolist()), reverse=True)
        parents, tokens, scores = [], [], []
        for score, index in winners:
            if not math.isfinite(score):
                continue
            row, token = divmod(index, logits.shape[-1])
            if token == eos:
                if score / step > best_score:
                    best_score, best = score / step, paths[row]
            else:
                parents.append(row)
                tokens.append(token)
                scores.append(score)
        beam = len(tokens)
        if not beam or step == limit:
            break
        paths = [paths[row] + [token] for row, token in zip(parents, tokens)]
        logits = advance(parents, tokens)
    return (best, best_score) if with_score else best


class Decoder:
    def __init__(self, qwen_dir: Path, adapter_path: Path):
        config = json.loads((qwen_dir / "config.json").read_text())
        expected = dict(model_type="qwen2", hidden_size=3584, num_hidden_layers=28,
                        vocab_size=152064, eos_token_id=_EOS, tie_word_embeddings=False)
        if config.get("model_file") is not None or any(config.get(k) != v for k, v in expected.items()):
            raise ValueError("Expected a local Qwen2.5-7B base model")
        self.tokenizer = Tokenizer.from_file(str(qwen_dir / "tokenizer.json"))
        if self.tokenizer.token_to_id("<|endoftext|>") != _EOS:
            raise ValueError("Expected the Qwen2.5 base tokenizer")
        self.model, _ = load_model(qwen_dir)
        dtype = self.model.model.norm.weight.dtype
        weights = mx.load(str(adapter_path))
        self.projection = []
        for i, shape in ((0, (2048, 768)), (2, (3584, 2048)), (3, (3584,))):
            key = f"modality_projection.{i}."
            self.projection.append((_take(weights, key + "weight", shape, dtype),
                                    _take(weights, key + "bias", shape[:1], dtype)))
        _attach(self.model, weights, dtype)
        if weights:
            raise ValueError(f"Unexpected FLARE tensor {next(iter(weights))}")
        anchor = self.tokenizer.encode("A", add_special_tokens=False).ids
        prompt = self.tokenizer.encode(_PROMPT, add_special_tokens=False).ids
        embed = self.model.model.embed_tokens
        self.anchor = embed(mx.array(anchor))
        self.suffix = embed(mx.array(prompt + [_EOS]))
        mx.eval(self.model.parameters(), self.projection, self.anchor, self.suffix)

    def _prefix(self, features):
        (w1, b1), (w2, b2), (scale, bias) = self.projection
        x = nn.gelu(mx.addmm(b1, features.astype(w1.dtype), w1.T))
        x = mx.fast.layer_norm(mx.addmm(b2, x, w2.T), scale, bias, 1e-5)
        return mx.concatenate([self.anchor, x, self.suffix])[None]

    def decode(self, features: mx.array, beam: int = 3, *, second=None, weight=0.5) -> str:
        return self.scored(features, beam, second=second, weight=weight)[0]

    def scored(self, features: mx.array, beam: int = 3, *, second=None, weight=0.5) -> tuple[str, float]:
        """Return text and mean token log probability, not a calibrated probability of correctness."""
        if features.ndim != 2 or features.shape[1] != 768:
            raise ValueError("Expected visual features [T,768]")
        if type(beam) is not int or not 1 <= beam <= 30:
            raise ValueError("Expected beam width 1 to 30")
        # A language prior can supply plausible words even with no visual signal.
        if features.shape[0] < 2 or not (
            mx.all(mx.isfinite(features)) & mx.any(features[1:] != features[0])
        ).item():
            return "", -math.inf
        prefix = self._prefix(features)
        if second is not None:
            if second.shape != features.shape or not 0 < weight < 1:
                raise ValueError("Expected synchronized features and a weight between 0 and 1")
            if not (mx.all(mx.isfinite(second)) & mx.any(second[1:] != second[0])).item():
                return "", -math.inf
            prefix = mx.concatenate([prefix, self._prefix(second)], axis=0)

        def combine(scores):
            if second is None:
                return scores
            # Each beam branch owns two KV histories. Combine token evidence
            # before pruning so both views always share the same text prefix.
            scores = scores.astype(mx.float32)
            return scores[::2] * (1 - weight) + scores[1::2] * weight

        cache = make_prompt_cache(self.model)
        # Evaluate the visual prefix once, and project only its last position.
        hidden = self.model.model(None, cache=cache, input_embeddings=prefix)
        logits = combine(self.model.lm_head(hidden[:, -1]))

        def advance(parents, tokens):
            if second is not None:
                parents = [2*p + i for p in parents for i in (0, 1)]
                tokens = [t for t in tokens for _ in range(2)]
            if parents != list(range(cache[0].keys.shape[0])):
                rows = mx.array(parents)
                for layer in cache:
                    layer.keys = layer.keys[rows]
                    layer.values = layer.values[rows]
            return combine(self.model(mx.array(tokens)[:, None], cache=cache)[:, -1])

        # Upstream terminates after step > prefix length. Only completed paths
        # count, and reserved or padded vocabulary IDs are never transcript text.
        ids, score = _search(logits, advance, beam, prefix.shape[1] + 1, _EOS, with_score=True)
        if not ids or any(token >= _EOS for token in ids):
            return "", -math.inf
        text = self.tokenizer.decode(ids, skip_special_tokens=True).strip()
        return text, score if text else -math.inf
