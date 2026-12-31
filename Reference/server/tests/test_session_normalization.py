"""CPU-only checks of emission pairing, adaptation and evaluation boundaries."""
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import conversation_controls as negatives, session_normalization as study, short_transfer


def test_moments_pool_by_pixel_not_clip_and_restore_hooks():
    layer = torch.nn.BatchNorm2d(1).eval()
    a, b = torch.zeros(1, 1, 2, 2), torch.full((2, 1, 3, 2), 2.)
    observed = torch.cat([a.flatten(), b.flatten()]).double()
    mu, var = study.combine(torch.tensor(0.), torch.tensor(1.), observed.mean(),
                            observed.var(correction=0))
    assert study.collect(layer, lambda: (layer(a), layer(b))) == 1
    torch.testing.assert_close(layer.running_mean[0].double(), mu)
    torch.testing.assert_close(layer.running_var[0].double(), var)
    assert not layer._forward_pre_hooks and not layer.training


def test_nonfinite_data_does_not_partially_update_reader():
    model = torch.nn.Sequential(torch.nn.BatchNorm3d(2), torch.nn.BatchNorm3d(2)).eval()
    model[0].weight.data.fill_(float("nan"))
    with pytest.raises(ValueError, match="Unusable"):
        study.collect(model, lambda: model(torch.ones(1, 2, 3, 4, 4)))
    for layer in model:
        assert not layer._forward_pre_hooks and not torch.count_nonzero(layer.running_mean)
    with pytest.raises(ValueError, match="eval"):
        study.collect(model.train(), lambda: None)


def test_no_weight_change_if_data_collection_throws():
    layer = torch.nn.BatchNorm2d(2).eval()
    def failed():
        layer(torch.ones(1, 2, 3, 4))
        raise RuntimeError("interrupted")
    with pytest.raises(RuntimeError):
        study.collect(layer, failed)
    assert not layer._forward_pre_hooks
    torch.testing.assert_close(layer.running_var, torch.ones(2))


def test_unblinded_checks_never_reach_reader():
    with pytest.raises(ValueError, match="blinded"):
        study.predict(None, [dict(reference="wrong", role="check", path="invalid")], None)


def test_split_uses_each_unique_recording_once():
    rows = [dict(id=str(i), reference=f"Example number {i}") for i in range(300)]
    left, right = negatives.split(rows)
    assert negatives.split(rows[::-1]) == (left, right)
    assert len(left) == len(right) == 150 and set(left).isdisjoint(right)
    rows[-1]["reference"] = "EXAMPLE NUMBER 0."
    with pytest.raises(ValueError, match="distinct"):
        negatives.split(rows)


def test_challenge_keeps_best_impostor_with_five_worst_rivals(monkeypatch):
    entries = [SimpleNamespace(sim=.02 * i, ratio=1.) for i in range(12)]
    observed = []
    monkeypatch.setattr(negatives.gate, "evidence", lambda library, q: entries)
    monkeypatch.setattr(negatives.gate, "recover", lambda *args, **kwargs: None)
    monkeypatch.setattr(negatives.confidence, "extension", lambda rows: False)
    monkeypatch.setattr(negatives.confidence, "heuristic", lambda rows: observed.append(rows))
    negatives.check(["a"], ["b"], dict(samples=["a"], queries=[dict(id="b")]))
    assert observed[-1] == [entries[-1], *entries[4::-1]]
    with pytest.raises(ValueError, match="Contaminated"):
        negatives.check(["a"], ["a"], {})


def test_prompt_separation_precedes_image_access(tmp_path):
    held = [{"id": "train_00030", "reference": "See you tomorrow!"}]
    enrolled = [{"sha256": "a" * 64, "reference": "See you tomorrow"}]
    with pytest.raises(ValueError, match="shared prompt"):
        short_transfer.separate(held, enrolled, tmp_path)
