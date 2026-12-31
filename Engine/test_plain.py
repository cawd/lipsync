from pathlib import Path

import mlx.core as mx
import numpy as np
import pytest

from plain import Plain, normalize

PIECES = ["<s>", "<pad>", "</s>", "<unk>", "▁the", "s", "▁", "'", "▁cat", "▁sat", "t", "h", "e",
          "c", "a", "▁ca", "at", "▁th", "1"]


def tiny():
    rng = np.random.default_rng(0)
    width = 768

    def rand(*shape, scale=.03):
        return mx.array((rng.normal(size=shape) * scale).astype(np.float32))

    w = {"embed_tokens.weight": rand(len(PIECES), width, scale=.3)}

    def norm(key):
        w[key + ".weight"], w[key + ".bias"] = mx.ones(width), mx.zeros(width)

    def linear(key, out=width, inp=width):
        w[key + ".weight"], w[key + ".bias"] = rand(out, inp), rand(out)

    for i in range(6):
        layer = f"layers.{i}."
        for attention in ("self_attn", "encoder_attn"):
            norm(layer + attention + "_layer_norm")
            for proj in ("q_proj", "k_proj", "v_proj", "out_proj"):
                linear(f"{layer}{attention}.{proj}")
        norm(layer + "final_layer_norm")
        linear(layer + "fc1", 16)
        linear(layer + "fc2", width, 16)
    norm("layer_norm")
    model = Plain.__new__(Plain)
    model.pieces, model.w, model.table = PIECES, w, w["embed_tokens.weight"]
    model.positions = rand(128, width, scale=.3)
    return model


@pytest.fixture(scope="module")
def model():
    return tiny()


FEATURES = mx.array(np.random.default_rng(1).normal(size=(12, 768)).astype(np.float32))


def stepwise(model, features, ids):
    context = [model._kv(features[None], f"layers.{i}.encoder_attn") for i in range(6)]
    cache, total = [None] * 6, 0.0
    for step, (a, b) in enumerate(zip([2] + ids, ids + [2])):
        total += float(np.asarray(model._step([a], step, context, cache))[0, b])
    return total / (len(ids) + 1)


def test_normalize():
    assert normalize("  Don’t  STOP, Café-time! ") == "don't stop cafe time"
    assert normalize("...") == ""


def test_tokenize_prefers_fewest_pieces(model):
    assert model.tokenize("the cats") == [4, 8, 5]
    assert model.tokenize("tea") == [6, 10, 12, 14]
    assert model.tokenize("sat") == [9]
    assert model.tokenize("zebra") is None
    assert model.tokenize("?!") is None


def test_forced_score_matches_stepwise_decoding(model):
    texts = ["The cat sat.", "the", "the cat sat", "zebra", "cat " * 30]
    scored = model.score(FEATURES, texts)
    assert [t for t, _ in scored] == ["the cat sat", "the"]
    for text, value in scored:
        assert value == pytest.approx(stepwise(model, FEATURES, model.tokenize(text)), abs=1e-3)


def test_forced_score_empty_and_invalid(model):
    assert model.score(FEATURES, []) == []
    assert model.score(FEATURES, ["zebra"]) == []
    with pytest.raises(ValueError):
        model.score(FEATURES[:, :10], ["the"])


def test_local_forced_score_agrees_with_beam():
    weights = Path(__file__).parent / "models" / "visual.safetensors"
    if not weights.exists():
        pytest.skip("Requires prepared FLARE weights")
    real = Plain(weights)
    features = mx.array(np.random.default_rng(45).normal(size=(40, 768)).astype(np.float16))
    found = [(t, s) for t, s in real.candidates(features, beam=6) if "<unk>" not in t and normalize(t) == t]
    assert found
    scored = dict(real.score(features, [t for t, _ in found]))
    gaps = [abs(scored[t] - s) for t, s in found if t in scored]
    assert gaps and np.median(gaps) < .1
