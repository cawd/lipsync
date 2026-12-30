from itertools import product
import random
import pytest

torch = pytest.importorskip("torch")
from prime import motion_study as motion


def test_emissions_equal_exact_path_expectation_and_ignore_padding():
    logits = torch.tensor([[[.1,.7,.2],[.5,.4,.1],[.2,.6,.2],[.1,.2,.7]]],requires_grad=True)
    expected = 0.
    for seq in product(range(3), repeat=3):
        counts = sum(x != 0 and (not i or x != seq[i-1]) for i,x in enumerate(seq))
        expected += counts * float(logits.detach()[0,range(3),list(seq)].prod())
    length, = motion.emissions(logits.log(), torch.tensor([3]))
    assert length.item() == pytest.approx(expected)
    length.backward()
    assert logits.grad.isfinite().all() and logits.grad[0,3].abs().sum() == 0


def test_stretch_preserves_order_and_does_not_move_lips_during_holds():
    x = torch.arange(320,dtype=torch.float32).view(-1,1)
    out = motion.stretch(x,random.Random(42))
    assert len(x) < len(out) <= 375
    assert torch.equal(torch.unique_consecutive(out,dim=0),x)
    assert torch.equal(out,motion.stretch(x,random.Random(42)))
    assert motion.stretch(x[:5],random.Random(1)).shape == (5,1)


def test_gate_rejects_missing_arms_and_lost_sentences():
    scores = {a:dict(words=761,clips=97,errors=435,exact=5) for a in ['prior',*motion.ARMS]}
    scores['pause'].update(errors=400,exact=4)
    assert motion.select(scores) is None
    scores['count'].update(errors=434,exact=6)
    scores['joint'].update(errors=434,exact=7)
    assert motion.select(scores)=='joint'
    del scores['control']
    with pytest.raises(ValueError):
        motion.select(scores)


def test_hold_compression_keeps_boundaries_and_skips_negligible_savings():
    from prime.dwell_transfer import gated
    from prime.dwell_check import reduce_hold
    x = torch.ones(210,3)
    x[:,0] += torch.arange(210)*.001
    short,uniform = gated(x, .1)
    assert 140 <= len(short)==len(uniform) < 210
    assert torch.equal(x[[0,-1]],short[[0,-1]])
    assert torch.diff(short[:,0]).min() > 0
    y = torch.eye(210)
    y[0:3]=y[0].clone()
    assert len(reduce_hold(y,.1)[0])==209
    assert len(gated(y,.1)[0])==210
    assert len(gated(x[:199],.1)[0])==199


def test_dashboard_requires_closed_study(tmp_path):
    import json
    from prime.dashboard import motion_results
    assert motion_results(tmp_path) is None
    names = ["prior",*motion.ARMS]
    scores = {n:dict(clips=97,words=761,errors=435,exact=5,best3=400) for n in names}
    test = dict(clips=101,words=812,errors=560,exact=0,best3=536,private="hidden")
    (tmp_path/"decision.json").write_text(json.dumps(dict(winner=None,trial="joint",scores=scores)))
    (tmp_path/"regression.json").write_text(json.dumps(dict(prior=test,trial=test)))
    (tmp_path/"speed.json").write_text(json.dumps(dict(observations=[0]*24,prior_ms=100, trial_ms=100)))
    (tmp_path/"closed").touch()
    result = motion_results(tmp_path)
    assert len(result["dev"])==5 and "hidden" not in json.dumps(result)
    test["clips"] = 100
    (tmp_path/"regression.json").write_text(json.dumps(dict(prior=test,trial=test)))
    with pytest.raises(ValueError):
        motion_results(tmp_path)
