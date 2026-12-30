"""Small CPU tests of the adaptation driver. No checkpoint or recordings."""
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import speaker_depth as s

nn = torch.nn


class Delta(nn.Module):
    def __init__(self, layer, rank):
        super().__init__()
        self.down = nn.Linear(layer.in_features, rank, bias=False)
        self.up = nn.Linear(rank, layer.out_features, bias=False)
        nn.init.zeros_(self.up.weight)

    def forward(self,x):
        return self.up(self.down(x))


def fixture():
    model = nn.Module()
    model.encoder = nn.Linear(3,2)
    model.proj_encoder = nn.Linear(4,3)
    model.decoder = nn.Linear(2,1)
    rows = [(torch.ones(5,4)*i/24, torch.tensor([1,2]), None) for i in range(24)]
    return model.eval().requires_grad_(False), rows


def test_train_only_encoder_and_low_rank_projection_rollback():
    video,rows = fixture()
    params = {k:v.clone() for k,v in video.named_parameters()}
    visits = []
    def objective(reader,data):
        x,y = data[0]
        visits.append(x[0,0].item())
        return (reader.encoder(reader.proj_encoder(x)) - 2.).square().sum()

    state = s.full_encoder(video,rows,Delta,objective)
    assert len(visits) == 96
    assert all(len(set(visits[i:i+24])) == 24 for i in range(0,96,24))
    assert set(state) == {"encoder.weight","encoder.bias",s.PROJECTION}
    assert all(not v.requires_grad and not torch.equal(v,params[k]) for k,v in state.items())
    assert all(torch.equal(params[k],v) and not v.requires_grad and v.grad is None
               for k,v in video.named_parameters())
    assert not video.proj_encoder._forward_hooks
    replica = s.full_encoder(video,rows,Delta,objective)
    assert all(torch.equal(v,replica[k]) for k,v in state.items())


def test_aborted_update_restores_every_parameter():
    video,rows = fixture()
    original = video.encoder.weight.clone()
    def broken(*args):
        with torch.no_grad():
            video.encoder.weight.fill_(7)
        raise RuntimeError("fixture")
    with pytest.raises(RuntimeError,match="fixture"):
        s.full_encoder(video,rows,Delta,broken)
    assert torch.equal(original,video.encoder.weight)
    assert not video.proj_encoder._forward_hooks
    assert not any(p.requires_grad or p.grad is not None for p in video.parameters())


def test_forbid_changes_to_language_or_broken_tensors():
    video, _ = fixture()
    for packet in ({"decoder.weight":video.decoder.weight}, {"encoder.weight":torch.ones(4)},
                   {"encoder.weight":torch.full_like(video.encoder.weight,float("nan"))}):
        with pytest.raises(ValueError):
            with s.restore(video,packet):
                raise AssertionError("Rejected parameters were installed")


def test_no_reference_or_repeat_can_reach_decoder():
    r = dict(id=0,role="check")
    with pytest.raises(ValueError,match="blind checks"):
        s.decode(None,[dict(r,reference="example")],dict.fromkeys(s.ARMS))
    with pytest.raises(ValueError,match="blind checks"):
        s.decode(None,[r,r],dict.fromkeys(s.ARMS))


def test_panel_counts_insertions_and_exact_regressions():
    rows = [dict(session=k) for k in [1,2,2]]
    refs = ["as soon","as we","arrive"]
    data = dict(projection=[["as soon"],["we"],["arrive"]],attention=[["now"],["as we"],["arrive"]],
                encoder=[["as soon"],["as we"],["arrive and go"]])
    output = s.panel(rows,refs,data,list(range(3)))
    effect = output["comparisons"]["attention_vs_projection"]
    assert (effect["exact_gained"], effect["exact_lost"]) == (1,1)
    assert output["scores"]["encoder"]["insertions"] == 2
    assert output["sessions"] == 2 and output["words"] == 5


def test_invalid_alignment_cannot_start_fit():
    _, rows = fixture()
    rows[0] = (rows[0][0],torch.tensor([1,1,1,1]),None)
    with pytest.raises(ValueError,match="alignment"):
        s.validate(rows)
    assert s.protocol("stock")["previous"] is None
    with pytest.raises(ValueError):
        s.protocol("wrong")
