"""Offline candidate selection with Qwen3.5-9B. No free-form generation."""
import json
import math
from pathlib import Path

import mlx.core as mx
from mlx_lm.utils import load_model
from tokenizers import Tokenizer


def shortlist(candidates, count=10):
    unique = {}
    for text, score in candidates:
        text = " ".join(text.split())
        if text and "<unk>" not in text and math.isfinite(score):
            unique[text] = max(score, unique.get(text, -math.inf))
    return sorted(unique.items(), key=lambda pair: -pair[1])[:count]


class Reranker:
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

    def _scores(self, texts):
        """Score the actual continuation tokens, excluding the prefix and right padding."""
        tokens = [self.prefix + self.tokenizer.encode(" " + t.capitalize()).ids + self.period
                  for t in texts]
        width = max(map(len, tokens))
        # Bound the vocabulary projection even for a long hold.
        if width * len(tokens) > 256 and len(tokens) > 1:
            mid = len(texts) // 2
            return self._scores(texts[:mid]) + self._scores(texts[mid:])
        start = len(self.prefix)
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
