from types import SimpleNamespace

import pytest

torch=pytest.importorskip("torch")
from prime import average_scores as scores, reader_average as avg


def test_three_complete_folded_packets_and_no_input_mutation():
    names=avg.clean.QV | {avg.depth.PROJECTION}
    packets=[{key:torch.tensor([float(i)]) for key in names} for i in (1,2,6)]
    result=avg.combine(packets)
    assert len(result)==25 and all(v.item()==3 for v in result.values())
    assert packets[0][avg.depth.PROJECTION].item()==1
    with pytest.raises(ValueError):
        avg.combine(packets[:2])
    packets[2][avg.depth.PROJECTION]=torch.tensor([float("nan")])
    with pytest.raises(ValueError):
        avg.combine(packets)
    del packets[2][avg.depth.PROJECTION]
    with pytest.raises(ValueError):
        avg.combine(packets)


def test_midpoint_changes_encoder_only(monkeypatch):
    def make(value):
        v=torch.nn.Module()
        v.proj_encoder=torch.nn.Linear(2,2)
        v.decoder=torch.nn.Linear(2,2)
        v.eval().requires_grad_(False)
        for p in v.parameters():
            p.fill_(value)
        return SimpleNamespace(video=v)
    monkeypatch.setattr(avg.clean.day,"stock",lambda:make(0))
    monkeypatch.setattr(avg.clean,"load_clean",lambda *args:make(2))
    assert [avg.design(name)["mix_before_fit"] for name in avg.MODELS]==[0,.5,1]
    m=avg.reader("midpoint")
    assert torch.all(m.video.proj_encoder.weight==1)
    assert torch.all(m.video.decoder.weight==2)
    with pytest.raises(ValueError):
        avg.reader("best")


def test_averaging_must_improve_word_errors_while_retaining_whole_phrases():
    def check(w,x):
        return scores.improves(dict(stock_averaged=dict(errors=4,exact=3),
                                    midpoint_averaged=dict(errors=w,exact=x)))
    assert check(3,3)
    assert not check(3,2)
    assert not check(4,4)


def test_average_comparisons_pair_each_fit_on_the_same_sessions():
    predictions={f"{m}_{tag}":[["one"],["two"],["three"]] for m in avg.MODELS for tag in avg.ARMS}
    predictions["stock_averaged"][0]=["wrong"]
    result=scores.paired([dict(session=i) for i in range(3)],["one","two","three"],predictions)
    assert len(result["comparisons"])==11
    assert result["comparisons"]["midpoint_averaged_vs_stock_averaged"]["sessions_improved"]==1
    assert result["comparisons"]["stock_averaged_vs_stock_fit42"]["sessions_hurt"]==1
    assert scores.improves(result["scores"])
