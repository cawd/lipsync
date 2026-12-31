from types import SimpleNamespace
import json
import sys

import pytest

torch=pytest.importorskip('torch')
from prime import clean_transfer as c


def test_separate_stock_reference_requires_the_same_architecture_and_queries(tmp_path):
    held=[dict(path="a"),dict(path=None)]
    reference={key:dict(attention=[["rain"],[""]]) for key in c.GROUPS}
    other=dict(design=c.stock_design(),device="NVIDIA A100",**reference)
    other["later"]=dict(attention=[["sun","rain"],[""]])
    path=tmp_path/"control.json"
    def check():
        path.write_text(json.dumps(other))
        return c.override_baseline(path,reference,[held]*3)
    result,meta=check()
    assert result==other
    assert meta["changed_first_choices"]==dict(reserve=0,later=1,days=0)
    assert len(meta["sha256"])==64
    for broken in ([["rain"]],[["rain"],["sun"]],[["rain"],[""],["sun"]]):
        other["later"]=dict(attention=broken)
        with pytest.raises(ValueError):
            check()
    other["later"]=reference["later"]
    other["design"]["recipe"]["seed"]=17
    with pytest.raises(ValueError):
        check()


def test_clean_inputs_exclude_the_older_tal1_prior():
    protocol=c.design("a"*64,"b"*64)
    assert protocol["days"]==c.tal.INDEX and len(protocol["controls"])==2
    assert protocol["recipe"]["previous"] is None
    assert protocol["prior"]["clips"]==8775 and protocol["four_steps"]==[16,96]
    with pytest.raises(ValueError):
        c.design(c.session.paired.PUBLIC_PRIOR,"b"*64)


def test_swapping_only_the_full_donor_fit():
    first,second=({k:{"speaker":s} for k in c.KEYS[:-1]} for s in (1,2))
    a,b=c.cross(first,second)
    assert a["other_attention"] is second["attention"] and b["other_attention"] is first["attention"]
    for key in c.KEYS[:-1]:
        assert a[key] is first[key] and b[key] is second[key]
    with pytest.raises(ValueError):
        c.cross(first,first)
    with pytest.raises(ValueError):
        c.cross(first,b)


def test_four_uses_no_extra_crop_and_replays_just_four(monkeypatch):
    support=[dict(session=i%2,path=str(i),reference="hello",role="fit") for i in range(24)]
    history=[]
    def columns(model,rows):
        history.append([r["path"] for r in rows])
        return {r["path"]: torch.zeros((12,5)) for r in rows}
    def run(model,data,idx,recipe,**kw):
        assert len(data)==4 and list(idx)==list(range(4)) and recipe==c.clean.RECIPES["attention"]
        history.append(kw)
        return {}
    monkeypatch.setattr(c.depth.few,"features",columns)
    monkeypatch.setitem(sys.modules,"personal_study",SimpleNamespace(fit=run))
    fake=SimpleNamespace(labels=lambda _:torch.tensor([0]))
    assert set(c.mini(fake,support[:4]))=={"four","four_repeated"}
    assert history==[["0","1","2","3"],dict(seed=42,epochs=4),dict(seed=42,epochs=24)]
    with pytest.raises(ValueError):
        c.mini(fake,support)
    with pytest.raises(ValueError):
        c.mini(fake,support[::2][:4])
    support[6]['role']="check"
    with pytest.raises(ValueError):
        c.fit(fake,support)
