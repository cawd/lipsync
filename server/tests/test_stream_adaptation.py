from collections import Counter
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from types import SimpleNamespace
import sys

import pytest
torch = pytest.importorskip("torch")
from prime import stream_adaptation as study
from test_clean_panel import video
from test_speaker_depth import Delta
from test_temporal_gain import objective


@pytest.mark.parametrize("arm", study.STREAM)
def test_incremental_updates_use_only_labels_available_at_each_step(arm):
    order = list(study.updates(arm, 1248))
    assert len(order) == 4992
    assert order[:96] == list(study.updates("refit", 24))
    for n in study.MILESTONES:
        assert order[:4*n] == list(study.updates(arm, n))
        assert study.protocol("stock", arm, n)["seen"] == (24 if arm == "repeat" else n)
    for i in range(24,1248):
        a,b,c,d = order[4*i:4*i+4]
        if arm == "fresh":
            assert a == b == c == d == i
        elif arm == "replay":
            assert b == d == i and a != c and max(a,c) < i
        else:
            assert max(a,b,c,d) < 24
    if arm == "repeat":
        assert Counter(order) == Counter({i:208 for i in range(24)})


def test_exposures_and_offline_budgets_are_fixed():
    assert Counter(study.updates("refit",192)) == Counter({i:4 for i in range(192)})
    for arm, n in (("replay",3),("unknown",24)):
        with pytest.raises(ValueError):
            list(study.updates(arm,n))
    with pytest.raises(ValueError):
        list(study.rollout(lambda i: float("nan"), "fresh", [24]))
    seq = []
    results = list(study.rollout(lambda i: seq.append(i) or 1, "replay", [24,96,192]))
    assert seq == list(study.updates("replay",192))
    assert [r["steps"] for _,r in results] == [96,288,384]


def test_enrollment_matches_old_fit_and_failure_reverts_hooks(monkeypatch):
    monkeypatch.setitem(sys.modules, "avsr", SimpleNamespace(ProjectionAdapter=Delta, Recognizer=object))
    ref = spec_from_file_location("reference", Path(study.__file__).with_name("personal_study.py"))
    reference = module_from_spec(ref)
    monkeypatch.setattr(sys,"path",list(sys.path))
    ref.loader.exec_module(reference)
    monkeypatch.setattr(reference.ft, "joint_loss", objective)
    model = SimpleNamespace(video=video())
    old = {k: p.detach().clone() for k,p in model.video.named_parameters()}
    data = [(torch.rand(8, model.video.proj_encoder.in_features),torch.tensor([i+1]),None)
            for i in range(24)]
    expected = reference.fit(model,data,range(24),study.clean.RECIPES["attention"])
    with study.learner(model.video,data,Delta,objective) as (train,snapshot):
        list(study.rollout(train,"replay",[24]))
        actual = snapshot()
    assert len(actual) == len(expected) == 25
    assert all(torch.equal(actual[k],v) for k,v in expected.items())
    with pytest.raises(IndexError):
        with study.learner(model.video,data,Delta,objective) as (train,_):
            train(24)
    assert all(torch.equal(old[k],p) for k,p in model.video.named_parameters())
    assert all(not m._forward_hooks for m in model.video.modules())


def packet():
    rows = [dict(id="a",sha256="0"*64,path="a"), dict(id="b",sha256="1"*64,path="b")]
    result = dict(device="NVIDIA test", domain="reserve", query_key=study.query_key(rows),
                  design=[study.protocol("stock","replay",n) for n in study.PHASES["early"]],
                  trace={str(n):details for n,details in study.rollout(
                      lambda i:1.0, "replay",study.PHASES["early"])},
                  frontend_seconds=1., decode_seconds=1.,
                  predictions={str(n):[["early"],["late"]] for n in study.PHASES["early"]})
    for t in result["trace"].values():
        t["seconds"] = 1.
    return rows,result


def test_scorer_requires_same_stream_order_and_finite_steps():
    from prime import stream_scores as sc
    rows,result = packet()
    def read(r):
        return sc.parse(result, "stock", "replay","early","reserve",r)
    assert read(rows)["24"] == [["early"],["late"]]
    with pytest.raises(ValueError):
        read(rows[::-1])
    result["trace"]["96"]["loss"] = float("nan")
    with pytest.raises(ValueError):
        read(rows)
    result["trace"]["96"]["loss"] = 0.
    del result["predictions"]["24"]
    with pytest.raises(ValueError):
        read(rows)


def test_status_requires_less_error_and_no_loss_of_exact_both_controls():
    from prime import stream_scores as sc
    scores = dict(initial=dict(errors=90,exact=2),repeat_192=dict(errors=110,exact=5),
                  replay_192=dict(errors=88,exact=4))
    assert not sc.improvement(scores,"replay")
    scores["replay_192"]["exact"] = 5
    assert sc.improvement(scores,"replay")
    scores["replay_192"]["errors"] = 90
    assert not sc.improvement(scores,"replay")


def test_mismatch_in_enrollment_blocks_reading_references(monkeypatch, tmp_path):
    from prime import stream_scores as sc
    rows,result = packet()
    monkeypatch.setattr(sc.camera,"queries",lambda root,domain:rows)
    def read(folder, base, arm, phase, domain, rows):
        return {"24":[[arm],["late"]]},dict(device="NVIDIA sample")
    monkeypatch.setattr(sc,"read",read)
    monkeypatch.setattr(sc.camera, "references", lambda *a:pytest.fail("Held data opened before validation"))
    with pytest.raises(ValueError, match="controls failed"):
        sc.score(tmp_path,tmp_path,"stock")
