"""Exercise the study with generated tokens only and no camera files."""
import json
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import conversation_transfer as trial


def test_provenance_tracks_both_distinct_updates(tmp_path):
    path = tmp_path / "fit.json"
    path.write_text(json.dumps({"packets": {"control": "a" * 64, "treatment": "b" * 64}}))
    info = trial.protocol(path)
    assert info["plan_sha256"] == trial.pack.PLAN
    assert info["fit_sha256"] == trial.digest(path)
    assert info["seed"] == 42 and info["beam"] == 6 and info["updates_per_fit"] == 96
    for broken in ({"control": "a" * 64}, {"control": "a" * 64, "treatment": "a" * 64},
                   {"control": "a" * 64, "treatment": "bad"}):
        path.write_text(json.dumps({"packets": broken}))
        with pytest.raises(ValueError):
            trial.protocol(path)


def test_checks_blind_before_fitting(monkeypatch):
    fit = [{"id": "train"}] * 24
    monkeypatch.setattr(trial.session, "support", lambda rows: {"unique24": rows})
    rows = [{"role": "check"}] * 199 + [{"role": "check", "reference": ""}]
    with pytest.raises(ValueError, match="blinded"):
        trial.predict_arm(None, fit, rows)


def test_sorted_inference_restores_the_original_order_and_failed_tracks(monkeypatch):
    fit = [{"id": "train"}] * 24
    monkeypatch.setattr(trial.session, "support", lambda rows: {"unique24": rows})
    rows = [dict(id=str(i), role="check", frames=150 - (i % 80), user=str(i // 50),
                 path=str(i) if i != 2 else None) for i in range(200)]
    events = []
    def features(_, records):
        events.append(("features", len(records)))
        return {}
    def learn(_, __, subset):
        assert subset == fit
        events.append(("fit", len(subset)))
        return torch.ones(1)
    def predict(_, __, records, weights, width):
        assert all(r["path"] for r in records)
        assert [r["frames"] for r in records] == sorted(r["frames"] for r in records)
        assert width == 6
        events.append(("decode", len(weights)))
        return [[r["id"]] for r in records]
    monkeypatch.setattr(trial.few, "features", features)
    monkeypatch.setattr(trial.few, "learn", learn)
    monkeypatch.setattr(trial.few, "predict", predict)
    model = SimpleNamespace(video=SimpleNamespace(proj_encoder=SimpleNamespace(
        weight=torch.zeros(1), _forward_hooks={})))
    got = trial.predict_arm(model, fit, rows)
    assert events == [("features", 24), ("fit", 24), ("features", 199), ("decode", 0), ("decode", 4)]
    for n in trial.SHOTS:
        assert got[n] == [[str(i)] if i != 2 else [""] for i in range(200)]


def test_comparisons_keep_enrollment_constant():
    assert len(trial.CONTRASTS) == 6
    for trial_key, control_key in trial.CONTRASTS:
        assert trial_key.split("_")[-1] == control_key.split("_")[-1]
    assert ("treatment_unique24", "control_unique24") in trial.CONTRASTS
