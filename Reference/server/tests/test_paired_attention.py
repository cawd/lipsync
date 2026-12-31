from math import log
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import paired_attention as p

nn = torch.nn


def test_divergence_is_symmetric_bounded_and_independent_of_common_bias():
    a = torch.tensor([[[30.,-5.,-8.]], [[-5.,-8.,30.]]], requires_grad=True)
    assert p.disagreement(a).item() == pytest.approx(log(2), abs=1e-5)
    assert p.disagreement(a.flip(0)).item() == pytest.approx(p.disagreement(a).item())
    assert p.disagreement(a+7).item() == pytest.approx(p.disagreement(a).item())
    assert abs(p.disagreement(a[:1].repeat(2,1,1)).item()) < 1e-6
    a = torch.tensor([[[.3,-.5,.2]], [[-.2,.1,.2]]],requires_grad=True)
    p.disagreement(a).backward()
    assert a.grad.isfinite().all() and (a.grad.norm(dim=-1)>0).all()


def test_seed_and_frozen_protocol_no_silent_new_arm():
    for seed in p.dose.SEEDS:
        spec=p.design(seed)
        assert spec["steps"]==96 and spec["epochs"]==4 and spec["seed"]==seed
        assert spec["arms"]==["both","consistent"]
        assert p.dose.design(seed)["epochs"]==12
    with pytest.raises(ValueError):
        p.design(5)


class Text(nn.Module):
    def forward(self,x):
        return x, None


def test_pair_loss_always_releases_temporary_hooks():
    video=SimpleNamespace(decoder=Text(),ctc=SimpleNamespace(ctc_lo=nn.Identity()))
    a = torch.randn(6,4,requires_grad=True)
    b = torch.randn(6,4,requires_grad=True)
    y = torch.tensor([1,2])
    def joint(reader,batch):
        x=torch.stack([f for f,t in batch])
        reader.decoder(x[:,:3])
        reader.ctc.ctc_lo(x)
        return x.mean()*0+1.
    row=a,y,b
    assert p.objective(video,row,consistency=False,joint=joint).item()==1.
    val=p.objective(video,row,consistency=True,joint=joint)
    assert val>1.
    val.backward()
    assert a.grad.isfinite().all() and b.grad.isfinite().all()
    assert not video.decoder._forward_hooks and not video.ctc.ctc_lo._forward_hooks
    with pytest.raises(ValueError):
        p.objective(video,(a,y,a),consistency=True,joint=joint)
    with pytest.raises(ValueError):
        p.objective(video,(a,y,b[1:]),consistency=True,joint=joint)
    with pytest.raises(ValueError):
        p.objective(video,row,consistency=True,joint=lambda v,x: 0)
    assert not video.decoder._forward_hooks and not video.ctc.ctc_lo._forward_hooks
    with pytest.raises(RuntimeError):
        p.objective(video,row,consistency=True,joint=lambda v,x: (_ for _ in ()).throw(RuntimeError()))
    assert not video.decoder._forward_hooks and not video.ctc.ctc_lo._forward_hooks
