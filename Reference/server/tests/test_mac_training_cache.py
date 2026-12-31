"""Cache compatibility, corruption recovery and gate checks with disposable tensors."""

import pytest

torch = pytest.importorskip("torch")
import mac_training_cache as cache_module
from mac_training_cache import TrainingCache
from samples import FRAME_BYTES
from train import prepare_training, split


def sample(i):
    return f"Test phrase {i}", bytes([i]) * (5 * FRAME_BYTES)


class Model:
    def __init__(self):
        self.video = torch.nn.Linear(2, 4)
        self.tokens = ["a", "b"]
        self.calls = 0

    def labels(self, phrase):
        return torch.tensor([1, 2])

    def features(self, clip):
        self.calls += 1
        return torch.arange(5 * 512).reshape(1, 5, 512).float() / 7 + clip[0]


@pytest.fixture
def local(tmp_path, monkeypatch):
    # These unit tests do not require the upstream source checkout or a model.
    monkeypatch.setattr(cache_module, "_implementation", lambda: b"version1")
    return tmp_path, Model(), [sample(i) for i in range(24)]


def test_only_new_features_are_extracted_and_candidates_are_always_rechecked(local):
    folder, model, inputs = local
    held_out = split(inputs)[1]
    adapter = torch.nn.Linear(3, 4)
    cold = TrainingCache(folder, model, held_out, 48)
    training, _ = prepare_training(model, inputs, [], cold)
    assert model.calls == 24
    assert cold.errors(None, lambda: 6) == 6
    assert cold.errors(adapter, lambda: 2, fresh=True) == 2

    warm = TrainingCache(folder, model, held_out, 48)
    after, _ = prepare_training(model, inputs, [sample(25)], warm)
    assert model.calls == 25
    for (_, actual), (_, expected) in zip(after, training):
        assert torch.equal(actual, expected)
    assert warm.errors(None, lambda: pytest.fail("Stock recomputed")) == 6
    assert warm.errors(adapter, lambda: pytest.fail("Prior recomputed")) == 2
    assert warm.errors(adapter, lambda: 3, fresh=True) == 3
    with torch.no_grad():
        adapter.bias.add_(1)
    assert warm.errors(adapter, lambda: 5) == 5


@pytest.mark.parametrize("change", ["checkpoint", "vocabulary", "code", "clip", "phrase"])
def test_cache_invalidates_on_any_input_to_the_comparison(local, monkeypatch, change):
    folder, model, inputs = local
    held_out = split(inputs)[1]
    cache = TrainingCache(folder, model, held_out, 48)
    cache.features(model, *held_out[0])
    cache.errors(None, lambda: 1)
    if change == "checkpoint":
        with torch.no_grad():
            model.video.weight.add_(1)
    if change == "vocabulary":
        model.tokens[0] = "other"
    if change == "code":
        monkeypatch.setattr(cache_module, "_implementation", lambda: b"version2")
    if change == "clip":
        held_out[0] = held_out[0][0], sample(99)[1]
    if change == "phrase":
        held_out[0] = "Another phrase", held_out[0][1]
    after = TrainingCache(folder, model, held_out, 48)
    after.features(model, *held_out[0])
    assert model.calls == 2
    assert after.errors(None, lambda: 4) == 4


def test_corruption_cannot_skip_evaluation_and_stale_entries_are_removed(local):
    folder, model, inputs = local
    make_cache = lambda: TrainingCache(folder, model, split(inputs)[1], 48)
    cache = make_cache()
    first = cache.features(model, *inputs[0])
    cache.errors(None, lambda: 1)
    for path in folder.iterdir():
        assert path.stat().st_mode & 0o077 == 0
        corrupt = bytearray(path.read_bytes())
        corrupt[-1] ^= 1
        path.write_bytes(corrupt)
    restored = make_cache()
    assert torch.equal(restored.features(model, *inputs[0]), first)
    assert model.calls == 2
    assert restored.errors(None, lambda: 8) == 8
    newer = make_cache()
    newer.features(model, *inputs[2])
    newer.prune()
    assert len(list(folder.glob("*.f32"))) == 1
    assert not list(folder.glob("*.wer"))


def test_only_native_worker_opts_in_to_feature_cache(tmp_path, monkeypatch):
    import mac_learn
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path))
    monkeypatch.setattr(mac_learn, "train_adapter", lambda *args, **kwargs: kwargs)
    assert mac_learn.train("parker", 4, print) == {
        "cache_dir": tmp_path / "parker/training-cache", "native_check": mac_learn.native_check}


def test_cache_is_bounded_across_interrupted_runs(local):
    folder, model, inputs = local
    for i in range(3):
        cache = TrainingCache(folder, model, split(inputs)[1], 1)
        prepare_training(model, inputs, [sample(30 + i)], cache)
        cache.errors(None, lambda: 8)
        cache.errors(torch.nn.Linear(2, 2), lambda: 7)
        cache.errors(torch.nn.Linear(2, 2), lambda: 6, fresh=True)
        # Simulate termination before cache.prune().
        assert len(list(folder.glob("*.f32"))) == 25
        assert len(list(folder.glob("*.wer"))) == 3


def test_new_candidate_cannot_displace_a_prior_comparison(local):
    folder, model, inputs = local
    held_out = split(inputs)[1]
    prior = torch.nn.Linear(2, 2)
    candidate = torch.nn.Linear(2, 2)
    cache = TrainingCache(folder, model, held_out, 48)
    cache.errors(None, lambda: 7)
    cache.errors(prior, lambda: 4)
    cache.errors(torch.nn.Linear(2, 2), lambda: 8)
    cache = TrainingCache(folder, model, held_out, 48)
    cache.errors(None, lambda: pytest.fail())
    cache.errors(candidate, lambda: 3, fresh=True)
    assert cache.errors(prior, lambda: pytest.fail()) == 4
    cache.prune()
    cache = TrainingCache(folder, model, held_out, 48)
    assert cache.errors(candidate, lambda: pytest.fail()) == 3
