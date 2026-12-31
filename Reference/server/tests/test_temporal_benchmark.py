import pytest

torch=pytest.importorskip("torch")
from prime import temporal_benchmark as t


@pytest.mark.parametrize("arm",t.ARMS)
def test_strength_verifies_the_folded_direction(arm):
    w=torch.randn(64,1,5,7,7)
    basis=t.gain.direction(w,arm)
    moved=w+.05*basis
    assert t.strength(w,moved,arm)==pytest.approx(0 if arm=="identity" else .05,abs=2e-6)
    with pytest.raises(ValueError):
        t.strength(w,moved+torch.ones_like(moved),arm)
    if arm!="identity":
        with pytest.raises(ValueError):
            t.strength(w,w+.2*basis,arm)


def test_needs_all_three_controls_and_no_exact_regression():
    scores={arm:dict(errors=5,exact=2) for arm in t.ARMS}
    scores["dynamic"]=dict(errors=4,exact=2)
    assert t.advances(scores)
    scores["static"]=dict(errors=5,exact=3)
    assert not t.advances(scores)
    scores["static"]=dict(errors=4,exact=2)
    assert not t.advances(scores)


def test_all_conditions_must_pass_identity_and_domain_audit():
    rows=[dict(id="one",path="a")]
    ref=dict(design=t.design("clean","later"),device="NVIDIA mock",seconds=1,
             trace=[{k:dict(seconds=1.,largest_gain=.01 if k!="identity" else 0.) for k in t.ARMS}],
             predictions=[dict(id="one",**{k:["a"] for k in t.ARMS})])
    assert set(t.parse(ref,"clean","later",rows))==set(t.ARMS)
    with pytest.raises(ValueError):
        t.parse(ref,"stock","later",rows)
    ref["trace"][0]["identity"]["largest_gain"]=.1
    with pytest.raises(ValueError):
        t.parse(ref,"clean","later",rows)
