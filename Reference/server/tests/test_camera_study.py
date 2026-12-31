import json
from types import SimpleNamespace

import numpy as np
import pytest

torch=pytest.importorskip("torch")
from prime import camera_study as c, camera_scores as sc, phone_generalization as phone


def test_four_per_person_union_omitted_from_all_queries():
    common=set("abcd")
    people={1:common|{"e"},2:common|{"f"},3:common|{"g"}}
    assert set(phone.select(people))==common
    assert phone.select(people)==phone.select(dict(reversed(people.items())))
    with pytest.raises(ValueError):
        phone.select({1:common})
    with pytest.raises(ValueError):
        # Four labels cannot cover all six users. Any fifth consumes every
        # available phrase for the user missing the sixth label.
        phone.select({t:set("abcdef")-{t} for t in "abcdef"})


@pytest.mark.parametrize("mode",("edge","reflect"))
def test_context_preserves_all_interior_rows_and_temporal_padding(mode):
    raw=np.random.default_rng(17).integers(0,256,size=(2,7,1,88,88),dtype=np.uint8)
    expected=np.pad(raw[...,11:77,:],((0,0),)*3+((11,11),(0,0)),mode=mode)
    x=torch.from_numpy(raw)
    output=c.frame_view(x,mode)
    assert torch.equal(torch.from_numpy(expected),output)
    assert torch.equal(output,c.frame_view(output,mode))
    assert torch.equal(output[...,11:77,:],x[...,11:77,:])
    def normalize(t):
        z=(t.float()/255-.421)/.165
        z[1,4:]=0
        return z
    assert torch.equal(normalize(output),c.frame_view(normalize(x),mode))
    assert not torch.equal(x,output)


def test_hook_is_temporary_including_after_failure():
    v=SimpleNamespace(frontend=torch.nn.Identity())
    frames=torch.rand(1,4,1,88,88)
    assert c.frame_view(frames,"original") is frames
    with pytest.raises(RuntimeError):
        with c.boundary(v,"edge"):
            assert torch.equal(v.frontend(frames),c.frame_view(frames,"edge"))
            with pytest.raises(ValueError):
                with c.boundary(v,"reflect"):
                    pass
            raise RuntimeError()
    assert v.frontend(frames) is frames
    with pytest.raises(ValueError):
        with c.boundary(v,"edge"):
            pass
    assert not v.frontend._forward_pre_hooks
    with pytest.raises(ValueError):
        c.frame_view(frames,"future")


def test_changed_fits_or_labeled_queries_rejected(tmp_path):
    support=[dict(id=str(i),role="fit",path=str(i),sha256=str(i),reference=str(i),user=str(i%4))
             for i in range(16)]
    held=[dict(id=str(i),role="check",path=str(i),sha256=str(i),user=str(i%4)) for i in range(16,126)]
    assert len(c.partition("dev",support,held))==4
    with pytest.raises(ValueError):
        c.partition("dev",support,[dict(held[0],reference="hello"),*held[1:]])
    recipe=c.design("stock","dev")
    p=tmp_path/"a.json"
    predictions=[dict(id=r["id"],**{a:["example"] for a in c.ARMS}) for r in held]
    d=dict(design=recipe,device="NVIDIA example",fit_seconds=10,total_seconds=15,predictions=predictions)
    p.write_text(json.dumps(d))
    assert len(sc.parse(p,"stock","dev",held)[0])==10
    with pytest.raises(ValueError):
        sc.parse(p,"clean","dev",held)
    with pytest.raises(ValueError):
        sc.parse(p,"stock","dev",held[::-1])
    predictions[0].pop("edge_edge")
    p.write_text(json.dumps(d))
    with pytest.raises(ValueError):
        sc.parse(p,"stock","dev",held)


def test_primary_requires_both_original_readers_and_preserving_exact_count():
    scores={k:dict(original_original=dict(errors=e,exact=x)) for k,e,x in
            (("stock",4,2),("clean",5,3))}
    for e,x,allowed in [(3,3,True),(3,2,False),(4,4,False)]:
        scores["clean"]["edge_edge"]=dict(errors=e,exact=x)
        assert sc.advances(scores)==allowed
