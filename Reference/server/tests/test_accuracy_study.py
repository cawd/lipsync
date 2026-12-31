import random
import pytest

pytest.importorskip("torch")
from prime.accuracy_study import duration_scale
from prime.meta_step import episodes
from prime.short_fit import tune


def test_enrollment_timing_only_compresses_unusually_long_holds():
    assert duration_scale(175, 10) == 1
    assert duration_scale(140, 10) == 1
    assert duration_scale(250, 10) == pytest.approx(.68)
    assert duration_scale(450, 10) == .63
    with pytest.raises(ValueError):
        duration_scale(0, 10)


def test_meta_updates_use_disjoint_draws_within_each_speaker():
    data = {key:[(key,i) for i in range(10)] for key in "abc"}
    trials = list(episodes(data, random.Random(42)))
    assert trials == list(episodes(data, random.Random(42)))
    assert {fit[0][0] for fit, _ in trials} == set(data)
    for fit, check in trials:
        assert len(fit) == len(check) == 4
        assert not set(fit) & set(check)
        assert len({k for k,_ in fit+check}) == 1


def test_short_fit_rejects_check_clips_before_tuning():
    with pytest.raises(ValueError, match="enrollment"):
        tune(None, {}, [dict(role="fit")]*3+[dict(role="test")])


def test_accuracy_dashboard_only_exposes_complete_aggregate_scores(tmp_path):
    import json
    from prime.dashboard import accuracy_results
    assert accuracy_results(tmp_path) == []

    def packet(n,w,keys):
        scores = dict(clips=n,words=w,exact=0,errors=n, private="hidden")
        return dict(scores={k:scores for k in keys} if keys else scores,
                    costs={k:[1]*n for k in keys} if keys else [1]*n)

    def put(key,obj):
        (tmp_path/(key+".json")).write_text(json.dumps(obj))

    def tal(keys):
        return {role:packet(n,w,keys) for role,n,w in
                [("dev",97,761),("test",101,812),("reserved",90,1694)]}
    put("tempo",dict(tal=tal(["raw6","tempo6","raw24"])))
    put("meta",tal(["fixed","learned"]))
    put("short-mixed-tal",tal([]))
    checks = dict(smoothed=dict(check=packet(100,1475,["raw6","raw24"])))
    for trial in ["specialist","adapt","deeper"]:
        put(trial,checks)
    (tmp_path/"closed").touch()
    result = accuracy_results(tmp_path)
    assert len(result)==22 and "hidden" not in json.dumps(result)
    checks["smoothed"]["check"]["costs"]["raw6"][5] = 3
    put("specialist",checks)
    with pytest.raises(ValueError):
        accuracy_results(tmp_path)
