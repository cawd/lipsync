"""No personal files or real model required."""
import json
from types import SimpleNamespace

import pytest

pytest.importorskip("torch")
np = pytest.importorskip("numpy")

from light_study import (Frontend, LIGHTS, PLANS, TEST_LIGHTS, datasets, rank,
                         relight, save)
from samples import FRAME_BYTES
from train import _phrase_key


def clip(k):
    return bytes([k]) * (5 * FRAME_BYTES)


def calibration():
    return [(f"Base {i}", clip(i)) for i in range(24)]


def test_split_excludes_aliases_and_duplicate_video_and_keeps_repeats_together():
    feedback = [(f"Old {i}", clip(40 + i)) for i in range(9)]
    feedback += [("Óld 1!", clip(50)), ("BASE_7", clip(51)), ("Alias", clip(15)),
                 ("Dup", clip(43))]
    recent = [("Old 1", clip(52)), ("Base 19", clip(53)), ("Different", clip(47)),
              ("Fresh", clip(54)), ("Dup", clip(54)), ("Other", clip(3))]
    base, held, training, dev, blind = datasets(calibration(), feedback, recent)
    assert len(base) == 18 and [v[0] for _, v in held] == [3, 7, 11, 15, 19, 23]
    assert len(training) + len(dev) == 10 and blind == [("Fresh", clip(54))]
    assert sum(_phrase_key(t) == "old1" for t, _ in dev) == 2
    for group in (base, held, training, dev, blind):
        for other in (base, held, training, dev, blind):
            if other is group:
                continue
            assert not ({_phrase_key(t) for t, _ in group} & {_phrase_key(t) for t, _ in other})
            assert not ({v for _, v in group} & {v for _, v in other})


def test_ambiguous_calibration_is_rejected():
    base = calibration()
    base[-1] = ("BÁSE 0!", clip(33))
    with pytest.raises(ValueError, match="distinct"):
        datasets(base, [], [])


def test_relighting_is_static_monotone_and_distinct_from_development_curves():
    video = np.tile(np.linspace(0, 255, 88, dtype=np.uint8)[None, :], (5 * 88, 1)).tobytes()
    assert relight(video, "ambient") is video
    transformed = set()
    for name in LIGHTS:
        frames = np.frombuffer(relight(video, name), dtype=np.uint8).reshape(5, 88, 88)
        assert np.all(frames == frames[0])
        assert np.all(np.diff(frames.astype(np.int16), axis=-1) >= 0)
        transformed.add(frames.tobytes())
    assert len(transformed) == len(LIGHTS)
    for _, schedule in PLANS.values():
        assert set(schedule).intersection(TEST_LIGHTS) == {"ambient"}
    assert relight(clip(110), "dim")[0] < 110 < relight(clip(110), "bright")[0]
    assert relight(clip(110), "side")[0] < relight(clip(110), "side")[87]
    with pytest.raises(ValueError):
        relight(b"short", "dim")


def test_cache_and_scoring_do_not_repeat_frontend_or_log_text(capsys):
    calls = []
    def extract(data):
        calls.append(data)
        return data
    model = SimpleNamespace(features=extract, hypotheses=lambda f, a: ["private"])
    frontend = Frontend(model)
    for _ in range(2):
        scores = frontend.score(None, [("Private", clip(100))], TEST_LIGHTS)
        assert rank(scores) == (0., 0.)
    assert len(calls) == len(TEST_LIGHTS)
    assert capsys.readouterr() == ("", "")


def test_selection_weights_natural_and_synthetic_lighting_equally(tmp_path):
    scores = {k: {"phrase_wer": 0.2 if k == "ambient" else 0.4} for k in TEST_LIGHTS}
    assert rank(scores) == pytest.approx((0.6, 0.2))
    save(tmp_path, {"scores": scores})
    assert json.loads((tmp_path / "report.json").read_text()) == {"scores": scores}
    assert (tmp_path / "report.json").stat().st_mode & 0o077 == 0


def test_trial_scores_reserved_groups_only_after_development_selection(monkeypatch, tmp_path):
    import light_study
    import mac_adapter

    base, held, train, dev, blind = light_study.datasets(
        calibration(), [(f"Archived {i}", clip(i)) for i in range(24, 38)], [("New", clip(50))])
    fits = []
    checks = []
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path / "archive"))

    def fit(cache, rows, plan):
        assert not set(rows) & set(held + blind)
        if len(fits) < len(PLANS):
            assert not set(rows) & set(dev)
        fits.append(plan)
        return SimpleNamespace(state_dict=lambda: {}, name=plan)

    def score(adapter, rows, lights):
        if rows != dev:
            assert len(fits) == len(PLANS) + 1
        checks.append(rows)
        return {name: {"errors": 1, "words": 3, "phrase_wer": float(adapter.name != "gentle")}
                for name in lights}

    monkeypatch.setattr(light_study, "fit", fit)
    monkeypatch.setattr(mac_adapter, "export_projection", lambda _, dest: dest.write_bytes(b"test"))
    cache = SimpleNamespace(model=SimpleNamespace(base_id="synthetic"), score=score)
    result = light_study.trial(cache, (base, held, train, dev, blind), train + dev, tmp_path)
    assert checks == [dev] * len(PLANS) + [held, blind]
    assert result["selected"] == fits[-1] == "gentle"
    assert not (tmp_path / "archive").exists()
