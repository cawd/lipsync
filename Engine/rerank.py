"""Offline candidate selection with Qwen3.5-9B. No free-form generation."""
import json
import math
from pathlib import Path
import sys

import mlx.core as mx
from mlx.utils import tree_flatten
from mlx_lm.models.cache import ArraysCache, KVCache
from mlx_lm.utils import load_model
from tokenizers import Tokenizer

HEAD_TOKENS = 256    # vocabulary rows projected at once
BODY_TOKENS = 1024   # padded tokens in one pass through the model body


def shortlist(candidates, count=10):
    unique = {}
    for text, score in candidates:
        text = " ".join(text.split())
        if text and "<unk>" not in text and math.isfinite(score):
            unique[text] = max(score, unique.get(text, -math.inf))
    return sorted(unique.items(), key=lambda pair: -pair[1])[:count]


def _expand(cache, count):
    """A fresh copy of one prompt's cache for each of `count` candidates."""
    copies = []
    for layer in cache:
        if type(layer) is ArraysCache:
            copy = ArraysCache(size=len(layer.cache))
            copy.cache = [mx.repeat(state, count, axis=0) for state in layer.cache]
        elif type(layer) is KVCache:
            keys, values = layer.keys_and_values()
            copy = KVCache()
            copy.keys, copy.values = mx.repeat(keys, count, axis=0), mx.repeat(values, count, axis=0)
            copy.offset = layer.offset
        else:
            raise TypeError("Unsupported cache")
        copies.append(copy)
    return copies


class Reranker:
    # Cached prompt states: {tokens: layers}, valid only for `_cached_weights`.
    _prompts = None
    _cached_weights = ()
    _cache_failed = False

    def __init__(self, folder: Path):
        config = json.loads((folder / "config.json").read_text())
        text = config.get("text_config", {})
        if (config.get("model_file") is not None or config.get("model_type") != "qwen3_5"
                or text.get("hidden_size") != 4096 or text.get("num_hidden_layers") != 32
                or config.get("quantization", {}).get("bits") != 4):
            raise ValueError("Expected local 4-bit Qwen3.5-9B")
        self.tokenizer = Tokenizer.from_file(str(folder / "tokenizer.json"))
        model, _ = load_model(folder)
        self.lm = model.language_model
        self.prefix = self.tokenizer.encode("Some everyday English sentences:\n-").ids
        self.period = self.tokenizer.encode(".").ids

    def clear_cache(self):
        """Drop cached prompt states. Call after changing weights in place."""
        self._prompts, self._cached_weights = None, ()

    def _prompt_cache(self, tokens):
        """Model state after `tokens`. Rebuilt when the prompt or any weight changes."""
        weights = [self.lm.model] + [w for _, w in tree_flatten(self.lm.model.parameters())]
        if (self._prompts is None or len(weights) != len(self._cached_weights)
                or any(a is not b for a, b in zip(weights, self._cached_weights))):
            self._prompts, self._cached_weights = {}, weights
        key = tuple(tokens)
        if key not in self._prompts:
            cache = self.lm.make_cache()
            mx.eval(self.lm.model(mx.array([list(key)]), cache=cache), [c.state for c in cache])
            # Keep the default prompt and only the latest other one.
            default = tuple(self.prefix[:-1])
            self._prompts = {k: v for k, v in self._prompts.items() if k == default}
            self._prompts[key] = cache
        return self._prompts[key]

    def _scores(self, texts, prefix=None):
        """Score the actual continuation tokens, excluding the prefix and right padding.

        `prefix` optionally replaces the default prompt tokens for this call.
        """
        prefix = list(self.prefix if prefix is None else prefix)
        if not self._cache_failed and len(prefix) > 1 and texts:
            try:
                scores = self._cached_scores(texts, prefix)
                if all(map(math.isfinite, scores)):
                    return scores
            except Exception as exc:
                print("Prompt cache disabled:", type(exc).__name__, file=sys.stderr, flush=True)
                self._cache_failed = True
                self.clear_cache()
        return self._full_scores(texts, prefix)

    def _cached_scores(self, texts, prefix):
        """Run the shared prompt once, then every continuation after its last token."""
        cache = self._prompt_cache(prefix[:-1])
        tokens = [self.tokenizer.encode(" " + t.capitalize()).ids + self.period for t in texts]
        width = max(map(len, tokens))
        if width * len(tokens) > BODY_TOKENS and len(tokens) > 1:
            mid = len(texts) // 2
            return (self._cached_scores(texts[:mid], prefix)
                    + self._cached_scores(texts[mid:], prefix))
        batch = mx.array([prefix[-1:] + t[:-1] + [0] * (width - len(t)) for t in tokens])
        hidden = self.lm.model(batch, cache=_expand(cache, len(tokens)))
        rows = mx.array([i * width + j for i, t in enumerate(tokens) for j in range(len(t))])
        hidden = hidden.reshape(-1, hidden.shape[-1])[rows]
        targets = mx.array([token for t in tokens for token in t])
        logp = []
        for start in range(0, len(targets), HEAD_TOKENS):
            stop = start + HEAD_TOKENS
            logits = self.lm.lm_head(hidden[start:stop]).astype(mx.float32)
            actual = mx.take_along_axis(logits, targets[start:stop, None], axis=-1)[:, 0]
            logp.extend((actual - mx.logsumexp(logits, axis=-1)).tolist())
        scores, start = [], 0
        for t in tokens:
            scores.append(sum(logp[start:start + len(t)]) / len(t))
            start += len(t)
        return scores

    def _full_scores(self, texts, prefix):
        """Uncached reference: every candidate carries its own copy of the prompt."""
        tokens = [prefix + self.tokenizer.encode(" " + t.capitalize()).ids + self.period
                  for t in texts]
        width = max(map(len, tokens))
        # Bound the vocabulary projection even for a long hold.
        if width * len(tokens) > 256 and len(tokens) > 1:
            mid = len(texts) // 2
            return self._full_scores(texts[:mid], prefix) + self._full_scores(texts[mid:], prefix)
        start = len(prefix)
        batch = mx.array([t + [0] * (width - len(t)) for t in tokens])
        hidden = self.lm.model(batch[:, :-1])[:, start - 1:]
        logits = self.lm.lm_head(hidden).astype(mx.float32)
        actual = mx.take_along_axis(logits, batch[:, start:, None], axis=-1)[:, :, 0]
        logp = actual - mx.logsumexp(logits, axis=-1)
        return [sum(row[:len(t)-start]) / (len(t)-start)
                for row, t in zip(logp.tolist(), tokens)]

    def select(self, candidates):
        choices = shortlist(candidates)
        if not choices:
            return ""
        if len(choices) == 1:
            return choices[0][0]
        language = self._scores([text for text, _ in choices])
        if not all(map(math.isfinite, language)):
            return choices[0][0]
        return max(zip(choices, language, strict=True),
                   key=lambda pair: pair[0][1] + 0.25 * pair[1])[0][0]

    def rank(self, candidates, bias=None, keep=(), known=None):
        """Detailed ranking for learning reads. Returns (winner, rows).

        Each row is (text, flare, language, bias). `language` is None when Qwen
        did not run or failed. `bias` maps text to an additive adjustment. Texts
        in `keep` always reach Qwen, on top of the usual shortlist. `known` is an
        optional dict that reuses Qwen scores between calls. With no bias and
        nothing kept, the winner equals `select`.
        """
        bias = bias or {}
        everything = shortlist(candidates, count=None)
        if not everything:
            return "", []
        adjust = {text: bias.get(text, 0.0) for text, _ in everything}
        ordered = sorted(everything, key=lambda pair: -(pair[1] + adjust[pair[0]]))
        choices = ordered[:10] + [pair for pair in ordered[10:] if pair[0] in keep]
        language = [None] * len(choices)
        if len(choices) > 1:
            known = {} if known is None else known
            missing = [text for text, _ in choices if text not in known]
            if missing:
                known.update(zip(missing, self._scores(missing), strict=True))
            language = [known[text] for text, _ in choices]
            if not all(map(math.isfinite, language)):
                language = [None] * len(choices)
        rows = [(text, score, lm, adjust[text]) for (text, score), lm in zip(choices, language)]
        return max(rows, key=total)[0], rows


def total(row):
    """Combined score of one `Reranker.rank` row."""
    _, score, language, bias = row
    return score + bias + (0.0 if language is None else 0.25 * language)
