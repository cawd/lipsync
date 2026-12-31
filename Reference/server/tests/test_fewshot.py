import json

import pytest

torch = pytest.importorskip("torch")

from prime import fewshot_study as study
from prime.dashboard import fewshot_results
from prime.quick_latency import summarize


def test_controls_have_identical_support_and_rotate_only_within_split():
    rows = [dict(user=u, cohort=c, role="fit", reference=str(i))
            for c, users in [("dev", "abc"), ("test","de")] for u in users for i in range(4)]
    assert study.donor_map(rows) == dict(a="b", b="c", c="a", d="e", e="d")
    assert len(study.support(rows)) == 5
    with pytest.raises(ValueError):
        study.support(rows+[dict(rows[0], role="reserved")])
    with pytest.raises(ValueError):
        study.support(rows[:-1])
    with pytest.raises(ValueError):
        study.donor_map(rows+[dict(rows[0], cohort="test")])


def test_projection_follows_each_person_and_hook_is_removed(monkeypatch):
    model = torch.nn.Module()
    model.video = torch.nn.Module()
    projection = model.video.proj_encoder = torch.nn.Linear(1,1)
    projection.weight.data.fill_(3)
    projection.bias.data.fill_(1)
    rows = [dict(user=str(i%2), path=str(i)) for i in range(7)]
    clips = {r["path"]:torch.ones(2,1) for r in rows}
    weights = {"0":torch.tensor([[2.]]), "1":torch.tensor([[7.]])}
    def read(model, batches, width):
        return model.video.proj_encoder(torch.stack([x for x,_ in batches[0][0]]))[:,0,0].tolist()
    monkeypatch.setattr(study.beam,"predict",read)
    assert study.predict(model, clips, rows, weights, 6) == [3,8,3,8,3,8,3]
    assert study.predict(model, clips, rows, {}, 6) == [4]*7
    def fail(*args):
        raise ValueError("cancelled")
    monkeypatch.setattr(study.beam,"predict",fail)
    with pytest.raises(ValueError):
        study.predict(model, clips, rows, weights, 6)
    assert not projection._forward_hooks


def test_quick_timing_requires_equal_alternatives_and_counterbalancing():
    groups = dict(sample=[("hello",None)]*2)
    lines = []
    for key in ("exhaustive","original","original","exhaustive"):
        for i in range(2):
            lines.extend([f"study-ms {key} {i} {100 if key=='original' else 110} 90",
                          json.dumps([str(i),"hello","hello","hi"])])
        lines.append(f"{key} missing 0 median ms 105")
    pair = ("exhaustive","original")
    assert summarize(lines,groups,pair)["through_cleanup"]["paired_ms"] == -10
    with pytest.raises(ValueError):
        summarize(lines[:-1],groups,pair)
    lines[6] = lines[6].replace('"hi"', '"bye"')
    with pytest.raises(ValueError,match="changed"):
        summarize(lines,groups,pair)


def test_dashboard_checks_alignment_and_omits_individual_costs(tmp_path):
    assert fewshot_results(tmp_path) == []
    def report(n,w):
        data=dict(errors=n,exact=0,words=w,clips=n,private="hidden")
        keys=["base","adapt","fast","other"]
        return dict(scores={k:data for k in keys},costs={k:[1]*n for k in keys})
    tal=dict(tal=dict(dev=report(97,761),test=report(101,812),reserved=report(90,1694)))
    soni={v:dict(check=report(100,1475)) for v in ["native","smoothed"]}
    for key in ["stock","prior","camera"]:
        (tmp_path/(key+"-tal.json")).write_text(json.dumps(tal))
        (tmp_path/(key+"-soni.json")).write_text(json.dumps(soni))
    (tmp_path/"closed").touch()
    result=fewshot_results(tmp_path)
    assert len(result)==15 and "hidden" not in json.dumps(result)
    tal["tal"]["dev"]["costs"]["base"][1]=2
    (tmp_path/"stock-tal.json").write_text(json.dumps(tal))
    with pytest.raises(ValueError):
        fewshot_results(tmp_path)
