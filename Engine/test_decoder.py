"""Check FLARE projection, LoRA, cache positions, pruning and abstention offline."""

from pathlib import Path
from types import SimpleNamespace

import mlx.core as mx
import mlx.nn as nn
from mlx_lm.models.qwen2 import Model, ModelArgs
import numpy as np
import pytest

import decoder
from decoder import Decoder, _LoRA, _search


@pytest.mark.parametrize("bits", [4, 8, 16])
def test_lora_preserves_base_and_bias(bits):
    base = nn.Linear(64, 128)
    if bits < 16:
        base = base.to_quantized(bits=bits, group_size=64)
    x = mx.random.normal((2, 5, 64))
    a, b = mx.random.normal((16, 64)), mx.random.normal((128, 16))
    weights = {f"llm.base_model.model.lm_head.lora_{key}.default.weight": value
               for key, value in (("A", a), ("B", b))}
    layer = _LoRA(base, weights, "lm_head", mx.float32)
    assert not weights
    np.testing.assert_allclose(np.array(layer(x)), np.array(base(x) + x @ (2 * b @ a).T),
                               rtol=1e-4, atol=1e-4)
    with pytest.raises(ValueError, match="lm_head.lora_A"):
        _LoRA(base, weights, "lm_head", mx.float32)


def test_search_ranks_complete_paths_by_mean_and_abstains_without_eos():
    def advance(rows, tokens):
        assert rows == [0] and tokens == [1]
        return mx.array([[10.0, 0.0]])

    # The longer path trails at step 1 but has a better mean when completed.
    assert _search(mx.array([[0.1, 0.0]]), advance, 2, 2, eos=0) == [1]
    assert _search(mx.array([[0.0, 1.0]]), advance, 1, 1, eos=0) == []
    assert _search(mx.array([[0.0, float("nan")]]), advance, 1, 1, eos=0) == []


def test_cached_qwen_matches_full_prefix_after_branching(monkeypatch):
    reader = Decoder.__new__(Decoder)
    reader.model = Model(ModelArgs(
        model_type="qwen2", hidden_size=64, num_hidden_layers=2, intermediate_size=128,
        num_attention_heads=4, num_key_value_heads=2, rms_norm_eps=1e-6, vocab_size=64,
        tie_word_embeddings=False,
    ))
    prefix = mx.random.normal((1, 7, 64))
    reader._prefix = lambda _: prefix
    reader.tokenizer = SimpleNamespace(decode=lambda ids, **kwargs: "ok" if ids == [8] else "")

    def compare(logits, advance, beam, limit, eos, *, with_score):
        x = prefix
        for rows, tokens in (([0, 0, 0], [2, 4, 6]), ([2, 0, 0], [3, 8, 7]), ([1], [5])):
            expected = reader.model(None, input_embeddings=x)[:, -1]
            np.testing.assert_allclose(np.asarray(logits), np.asarray(expected), atol=1e-5)
            x = mx.concatenate([x[mx.array(rows)],
                                reader.model.model.embed_tokens(mx.array(tokens)[:, None])], axis=1)
            logits = advance(rows, tokens)
        expected = reader.model(None, input_embeddings=x)[:, -1]
        np.testing.assert_allclose(np.asarray(logits), np.asarray(expected), atol=1e-5)
        return [8], -0.5

    monkeypatch.setattr(decoder, "_search", compare)
    assert reader.decode(mx.random.normal((2, 768))) == "ok"
    assert reader.decode(mx.zeros((0, 768))) == ""
    assert reader.decode(mx.zeros((2, 768))) == ""
    assert reader.decode(mx.full((2, 768), float("nan"))) == ""
    with pytest.raises(ValueError, match="features"):
        reader.decode(mx.zeros((2, 512)))
    with pytest.raises(ValueError, match="beam"):
        reader.decode(mx.zeros((2, 768)), beam=0)


def test_prepared_stage3_and_real_qwen_prefix():
    root = Path(__file__).parent / "models"
    qwen, adapter = root / "qwen4", root / "adapter.safetensors"
    if not (qwen / "model.safetensors").exists() or not adapter.exists():
        pytest.skip("Requires local Qwen4 and FLARE stage 3 weights")
    torch = pytest.importorskip("torch")
    from torch.nn import functional as f

    reader = Decoder(qwen, adapter)
    assert len(reader.model.layers) == 28
    assert isinstance(reader.model.lm_head, _LoRA)
    x = mx.random.normal((5, 768))
    prefix = reader._prefix(x)
    suffix = [1458, 3114, 279, 2766, 25, 220, 151643]
    embedded = reader.model.model.embed_tokens(mx.array([32] + suffix))
    assert prefix.shape == (1, 6 + len(suffix), 3584)
    np.testing.assert_array_equal(np.asarray(prefix[0, 0]), np.asarray(embedded[0]))
    np.testing.assert_array_equal(np.asarray(prefix[0, 6:]), np.asarray(embedded[1:]))
    (w1, b1), (w2, b2), (scale, bias) = [
        tuple(torch.tensor(np.asarray(t), dtype=torch.float32) for t in pair)
        for pair in reader.projection
    ]
    hidden = f.gelu(f.linear(torch.tensor(np.asarray(x)), w1, b1))
    expected = f.layer_norm(f.linear(hidden, w2, b2), (3584,), scale, bias).numpy()
    actual = np.asarray(prefix[0, 1:6].astype(mx.float32))
    assert np.linalg.norm(actual - expected) / np.linalg.norm(expected) < 0.005


def test_dual_logits_follow_both_parent_histories(monkeypatch):
    reader = Decoder.__new__(Decoder)
    reader.model = Model(ModelArgs(
        model_type="qwen2", hidden_size=64, num_hidden_layers=2, intermediate_size=128,
        num_attention_heads=4, num_key_value_heads=2, rms_norm_eps=1e-6, vocab_size=64,
        tie_word_embeddings=False,
    ))
    reader._prefix = lambda x: x[None, :, :64]
    reader.tokenizer = SimpleNamespace(decode=lambda ids, **kw: "ok")
    a, b = mx.random.normal((2, 7, 768))
    def check(logits, advance, *args, **kw):
        x = mx.stack([a[:, :64], b[:, :64]])
        for rows, tokens in (([0, 0, 0], [2, 4, 6]), ([2, 0, 0], [3, 8, 7]), ([1], [5])):
            expected = reader.model(None, input_embeddings=x)[:, -1]
            np.testing.assert_allclose(np.asarray(logits), np.asarray(.75*expected[::2]+.25*expected[1::2]),
                                       atol=2e-5)
            parents = [2*i+j for i in rows for j in range(2)]
            ids = mx.array([t for t in tokens for _ in range(2)])[:, None]
            x = mx.concatenate([x[mx.array(parents)], reader.model.model.embed_tokens(ids)], axis=1)
            logits = advance(rows, tokens)
        return [8], -1.
    monkeypatch.setattr(decoder, "_search", check)
    assert reader.scored(a, second=b, weight=.25) == ('ok', -1.)
