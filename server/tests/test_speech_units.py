"""Isolated pronunciation probe tests using synthetic states and fake speakers."""
from types import SimpleNamespace
import pytest

torch=pytest.importorskip("torch")
from prime import speech_units as units
from prime import unit_scores


def test_speaker_control_and_unverified_text():
    rows=[dict(id=f"TaL80_{i:02d}fa_{j:03d}_aud") for i in range(1,58) for j in (1,2)]
    a,b=units.split_voices(rows)
    assert (len(a),len(b))==(104,10)
    assert not ({units.prior.user(rows[i]) for i in a} & {units.prior.user(rows[i]) for i in b})
    assert units.split_voices(rows)==(a,b)
    with pytest.raises(ValueError):
        units.split_voices(rows[:54])
    lex=SimpleNamespace(encode=lambda x:(2,2) if x=="known" else None)
    assert units.targets_for(lex,"known",2) is None
    assert units.targets_for(lex,"known",3)==(2,2)
    assert units.targets_for(lex,"unseen",100) is None


def test_probe_greedy_respects_blank_separators_and_unpadded_frames():
    cache=[torch.eye(3)[[0,1,1,0,1,2]],torch.eye(3)[[2,0,2]]]
    metrics=units.grade(torch.nn.Identity(),cache,[(1,1,2),(2,2)],[0,1])
    assert metrics==dict(clips=2,units=5,predicted=5,edits=0,error_rate=0)
    assert units.distance(['a','b','c'],['b','d'])==2


def test_auxiliary_penalties_match_gradient_strength_and_check_coverage():
    v=torch.tensor([1.,1.],requires_grad=True)
    losses=dict(phones=2*v.sum(),reversed=v.sum(),visemes=v.sum()*4)
    calibration=units.scale_gradients(v.sum(),losses,v)
    assert calibration["scales"]==dict(plain=0.,phones=.125,reversed=.25,visemes=.0625)
    with pytest.raises(ValueError):
        units.scale_gradients(v.sum(),{"phones":0*v.sum()},v)
    packet=dict(arm="phones",protocol={},panel=units.prior.PANELS["dev"],sha256="pin",
                eligible=451,seconds=1.,total_seconds=10.,
                trace=dict(calibration=calibration,primary_loss=[.5]*units.PASSES),
                predictions=[dict(id="one",zero=["a"],attention=["ab"])])
    def read():
        return unit_scores.parse(packet,"phones",[dict(id="one",path="a")],{},"pin")
    assert read()["attention"]==[["ab"]]
    packet["eligible"]=452
    with pytest.raises(ValueError):
        read()
    packet["eligible"]=451
    calibration["scales"]["phones"]=.5
    with pytest.raises(ValueError):
        read()


def test_improvement_must_survive_four_shot_and_negative_control():
    held=[dict(user=u) for u in ("x","y")]
    refs=["a b","c d"]
    wrong=[["a e"],["e f"]]
    correct=[[ref] for ref in refs]
    predictions={k:dict(zero=wrong,attention=wrong) for k in ("initial", *units.ARMS)}
    predictions["phones"]=dict(zero=correct,attention=correct)
    predictions["visemes"]=dict(zero=correct,attention=wrong)
    assert unit_scores.compare(held,refs,predictions)["passed"]==dict(phones=True,visemes=False)
    predictions["reversed"]["attention"]=correct
    assert not any(unit_scores.compare(held,refs,predictions)["passed"].values())
