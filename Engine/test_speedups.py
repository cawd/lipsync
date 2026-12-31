"""The caches and faster beam selection must reproduce the uncached results."""
from pathlib import Path
from types import SimpleNamespace
import zlib

import mlx.core as mx
import numpy as np
import pytest

import rerank
from plain import top_indices
from rerank import Reranker
from runner import LiveReader, unpack
from test_runner import clip
from visual import StreamCache, Visual

MODELS = Path(__file__).parent / "models"


# Beam selection

def full_sort(scores, count):
    return np.argsort(-scores, kind="stable")[:count]


@pytest.mark.parametrize("count", [2, 12, 24, 128])
def test_top_indices_match_stable_sort(count):
    rng = np.random.default_rng(count)
    for scale in (None, 3, 1):
        scores = rng.normal(size=12000).astype(np.float32)
        if scale:
            scores = np.round(scores * scale)  # many ties
        scores[:2] = -np.inf
        np.testing.assert_array_equal(top_indices(scores, count), full_sort(scores, count))


def test_top_indices_edge_cases():
    rng = np.random.default_rng(0)
    small = rng.normal(size=19).astype(np.float32)
    sparse = np.full(1000, -np.inf, np.float32)
    sparse[[5, 700, 9]] = [-1, -2, -1]
    broken = rng.normal(size=1000).astype(np.float32)
    broken[::100] = np.nan
    zeros = np.where(rng.random(1000) < .5, 0., -0.).astype(np.float32)
    for scores in (small, sparse, broken, zeros, np.full(50, -np.inf, np.float32)):
        np.testing.assert_array_equal(top_indices(scores, 24), full_sort(scores, 24))


# Front-end reuse

class FakeVisual:
    """Mixes each frame with two neighbors on either side, like the real stem."""

    def __init__(self):
        self.w = {"feature_extractor_video_lip.proj.weight": mx.array(1.)}
        self.calls = []

    def _streams(self, lips, face):
        self.calls.append(len(lips))
        x = lips.reshape(len(lips), -1).mean(axis=1)
        if face is not None:
            x = x + 3 * face.reshape(len(face), -1).mean(axis=1)
        mixed = np.convolve(np.pad(x, 2), [.1, .2, .4, .2, .1], mode="valid")
        return mx.array(mixed[:, None].astype(np.float32)) * self.w["feature_extractor_video_lip.proj.weight"]

    def _encode_streams(self, streams):
        return streams - streams.mean()

    def encode(self, lips, face=None):
        return self._encode_streams(self._streams(lips, face))


def frames(n=60, seed=0):
    return np.random.default_rng(seed).integers(256, size=(n, 88, 88), dtype=np.uint8)


def same(a, b):
    np.testing.assert_allclose(np.asarray(a), np.asarray(b), atol=1e-3)


@pytest.mark.parametrize("dual", [False, True])
def test_stream_cache_extends_a_growing_clip(dual):
    lips, face = frames(), frames(seed=1) if dual else None
    cut = lambda n: (lips[:n], face[:n] if dual else None)
    model = FakeVisual()
    cache = StreamCache(model)
    for n in (16, 26, 27, 27, 50):
        same(cache.encode(*cut(n)), FakeVisual().encode(*cut(n)))
    assert model.calls == [16, 14, 5, 27]
    same(cache.encode(*cut(60), keep=False), FakeVisual().encode(*cut(60)))
    assert model.calls[-1] == 14 and cache._saved is None


def test_stream_cache_recomputes_when_anything_differs():
    lips, face = frames(), frames(seed=1)
    model = FakeVisual()
    cache = StreamCache(model)

    def check(a, b):
        cache.encode(lips[:20], face[:20])
        same(cache.encode(a, b), FakeVisual().encode(a, b))
        assert model.calls[-1] == len(a)

    check(frames(30, seed=2), face[:30])
    check(lips[:30], frames(30, seed=2))
    check(lips[:15], face[:15])
    check(lips[:30], None)
    cache.encode(lips[:20], face[:20])
    model.w["feature_extractor_video_lip.proj.weight"] = mx.array(2.)
    cache.encode(lips[:30], face[:30])
    assert model.calls[-1] == 30


def test_stream_cache_owns_its_copy():
    lips = frames(40)
    model = FakeVisual()
    cache = StreamCache(model)
    cache.encode(lips[:20])
    lips[0] ^= 255
    cache.encode(lips[:30])
    assert model.calls == [20, 30]


def reader_with(model):
    reader = LiveReader.__new__(LiveReader)
    reader.visual, reader.streams = model, StreamCache(model)
    reader.decoder = SimpleNamespace(decode=lambda x, beam: "draft",
                                     candidates=lambda x, beam: [(str(len(x)), -1.)])
    reader.reranker = SimpleNamespace(select=lambda pairs: pairs[0][0])
    return reader


def test_reader_forgets_features_after_every_final():
    lips, face = unpack(clip(60).tobytes())
    reader = reader_with(FakeVisual())
    finals = [lambda: reader.transcribe(lips, face),
              lambda: reader.evidence(lips, face),
              lambda: reader.transcribe(np.zeros_like(lips), face),
              lambda: reader.evidence(np.zeros_like(lips), face)]
    for final in finals:
        reader.transcribe(lips[:20], face[:20], refine=False)
        reader.transcribe(lips[:30], face[:30], refine=False)
        assert reader.visual.calls[-2:] == [20, 14] and reader.streams._saved is not None
        final()
        assert reader.streams._saved is None
    assert reader.transcribe(lips, face) == "60"


def test_reader_ignores_cache_of_a_replaced_encoder():
    lips, face = unpack(clip(30).tobytes())
    reader = reader_with(FakeVisual())
    reader.transcribe(lips[:20], face[:20], refine=False)
    reader.visual = FakeVisual()
    reader.transcribe(lips, face, refine=False)
    assert reader.visual.calls == [30] and reader.streams._saved is None


def test_local_stream_cache_matches_full_encode():
    if not (MODELS / "visual.safetensors").exists():
        pytest.skip("Requires prepared FLARE weights")
    model = Visual(MODELS / "visual.safetensors")
    cache = StreamCache(model)
    lips, face = frames(40), frames(40, seed=1)
    cache.encode(lips[:16], face[:16])
    cache.encode(lips[:26], face[:26])
    actual = np.asarray(cache.encode(lips, face, keep=False), np.float32)
    expected = np.asarray(model.encode(lips, face=face), np.float32)
    assert (np.linalg.norm(actual - expected, axis=1) / np.linalg.norm(expected, axis=1)).max() < .01


# Qwen prompt cache

class Words:
    def encode(self, text):
        return SimpleNamespace(ids=[zlib.crc32(w.encode()) % 64 for w in text.split()])


def tiny_ranker():
    from mlx_lm.models.qwen3_5 import TextModel, TextModelArgs
    mx.random.seed(0)
    ranker = Reranker.__new__(Reranker)
    ranker.lm = TextModel(TextModelArgs(
        hidden_size=64, intermediate_size=128, num_hidden_layers=4, num_attention_heads=2,
        num_key_value_heads=1, head_dim=32, vocab_size=64, linear_num_value_heads=2,
        linear_num_key_heads=2, linear_key_head_dim=32, linear_value_head_dim=32,
        rope_parameters={"type": "default", "rope_theta": 10000, "partial_rotary_factor": .5}))
    ranker.lm.eval()
    ranker.tokenizer = Words()
    ranker.prefix, ranker.period = [1, 2, 3, 4, 5, 6], [7]
    return ranker


TEXTS = ["how are you", "fine", "we could meet after lunch tomorrow"]


def check_cached(ranker, texts=TEXTS, prefix=None):
    scores = ranker._scores(texts, prefix)
    assert not ranker._cache_failed
    expected = ranker._full_scores(texts, ranker.prefix if prefix is None else prefix)
    np.testing.assert_allclose(scores, expected, atol=2e-3)
    return scores


def test_cached_scores_match_and_reuse_the_prompt():
    ranker = tiny_ranker()
    first = check_cached(ranker)
    saved = dict(ranker._prompts)
    assert check_cached(ranker) == first
    check_cached(ranker, ["fine"])
    assert all(ranker._prompts[k] is v for k, v in saved.items())


def test_cached_scores_split_large_batches(monkeypatch):
    ranker = tiny_ranker()
    monkeypatch.setattr(rerank, "HEAD_TOKENS", 3)
    check_cached(ranker)
    monkeypatch.setattr(rerank, "BODY_TOKENS", 8)
    check_cached(ranker)


def test_prompt_cache_follows_a_variable_prefix():
    ranker = tiny_ranker()
    base = check_cached(ranker)
    other = check_cached(ranker, prefix=[9, 8, 7, 6, 5, 4, 3, 2])
    assert other != pytest.approx(base, abs=1e-4)
    check_cached(ranker, prefix=[11, 12])
    assert set(ranker._prompts) == {(1, 2, 3, 4, 5), (11,)}
    assert check_cached(ranker) == base
    ranker.prefix[0] = 20
    check_cached(ranker)
    assert list(ranker._prompts) == [(20, 2, 3, 4, 5)]
    # One token leaves nothing to cache.
    assert ranker._scores(TEXTS, [5]) == ranker._full_scores(TEXTS, [5])


def test_prompt_cache_follows_replaced_weights():
    ranker = tiny_ranker()
    base = check_cached(ranker)
    layer = ranker.lm.model.layers[0].mlp.down_proj
    layer.weight = layer.weight * 4
    assert check_cached(ranker) != pytest.approx(base, abs=1e-4)
    ranker.lm = tiny_ranker().lm
    np.testing.assert_allclose(check_cached(ranker), base, atol=1e-5)
    ranker.clear_cache()
    assert ranker._prompts is None


def test_prompt_cache_failure_falls_back(capsys):
    ranker = tiny_ranker()
    expected = ranker._full_scores(TEXTS, ranker.prefix)
    ranker._cached_scores = lambda texts, prefix: [float("nan")] * len(texts)
    assert ranker._scores(TEXTS) == expected
    del ranker._cached_scores
    ranker.lm.make_cache = lambda: [object()] * 4
    assert ranker._scores(TEXTS) == expected
    assert ranker._cache_failed and ranker._prompts is None
    assert "Prompt cache disabled" in capsys.readouterr().err
    assert ranker._scores(TEXTS) == expected


def test_local_cached_scores_match_full_scores():
    folder = MODELS / "qwen35-9b"
    if len(list(folder.glob("*.safetensors"))) != 2:
        pytest.skip("Requires local Qwen3.5 weights")
    ranker = Reranker(folder)
    context = ranker.prefix[:-1] + ranker.tokenizer.encode("\n- I missed the bus this morning.\n-").ids
    for prefix in (ranker.prefix, context):
        scores = ranker._scores(TEXTS, prefix)
        assert not ranker._cache_failed
        np.testing.assert_allclose(scores, ranker._full_scores(TEXTS, prefix), atol=.1)
