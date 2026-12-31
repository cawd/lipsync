"""No downloads or real mouths. Synthetic reader with the 25 named layers."""
import pytest
torch = pytest.importorskip("torch")
from prime import meta_gains as meta

nn = torch.nn


def toy():
    video = nn.Module()
    video.proj_encoder = nn.Linear(2, 2)
    video.encoder = nn.Module()
    video.encoder.encoders = nn.ModuleList()
    for _ in range(12):
        block = nn.Module()
        block.self_attn = nn.Module()
        block.self_attn.linear_q = nn.Linear(2, 2)
        block.self_attn.linear_v = nn.Linear(2, 2)
        video.encoder.encoders.append(block)
    return video.eval().requires_grad_(False)


def source(person, take):
    key = f"TaL80_{person}_{take:03d}_sil"
    return dict(id=key, sha256=key, reference=key)


def test_episodes_and_placement():
    rows = [source(person,i) for person in ("01fa","02mb") for i in range(9,0,-1)]
    items = meta.episodes(rows+[source("03ma",1)])
    assert len(items)==2
    for (first,later),user in zip(items,("01fa","02mb")):
        assert all(x["role"]=="fit" for x in first)
        assert [x["id"] for x in first+later]==[source(user,i)["id"] for i in range(1,9)]
    with pytest.raises(ValueError):
        meta.episodes(rows+[rows[0]])
    with pytest.raises(ValueError):
        meta.episodes([dict(rows[0], reference=rows[1]["reference"]), *rows[1:]])
    assert [sum(meta.group(k)==j for k in meta.KEYS) for j in range(4)]==[1,8,8,8]


def compute(video, query):
    outputs = [video.get_submodule(k[:-7])(query) for k in sorted(meta.KEYS)]
    return torch.stack(outputs).square().mean()


def test_hooks_are_equivalent_to_folded_weights_and_clear_even_on_exception():
    video = toy()
    originals = {k:p.clone() for k,p in video.named_parameters()}
    updates = {k:v+1. for k,v in originals.items() if k in meta.KEYS}
    change = meta.delta(video, updates)
    query = torch.ones(2, 2)
    theta = torch.tensor([.5, -.2, -.8, 1.], requires_grad=True)
    factors = meta.strengths(theta)
    with meta.modulate(video, change, factors):
        value = compute(video, query)
        value.backward()
    assert torch.all(theta.grad.abs()>0)
    assert all(torch.equal(p, originals[k]) for k,p in video.named_parameters())
    packet = meta.fold(video, change, factors.tolist())
    video.load_state_dict({**originals,**packet})
    torch.testing.assert_close(compute(video, query), value)
    with pytest.raises(RuntimeError):
        with meta.modulate(video, change, factors):
            raise RuntimeError("fake disconnect")
    assert not any(m._forward_hooks for m in video.modules())


def test_fits_only_bounded_scalars():
    video = toy()
    change = {k:torch.ones_like(p) for k,p in video.named_parameters() if k in meta.KEYS}
    query = torch.ones(2, 2)
    for width in (1,4):
        result = meta.learn(video, [(change,query)], width, compute)
        assert len(result)==4 and result[-1]["loss"] < result[0]["loss"]
        assert all(0 < g < 1 for g in result[-1]["gains"])
        assert all(p.grad is None for p in video.parameters())


def test_episode_holdout_is_one_real_day_and_not_an_interleaved_prefix():
    from prime import meta_transfer as transfer
    rows = [dict(id=i,role="fit",session=2-i%2,user=f"day{i}") for i in range(8)]
    fit = transfer.first_day(rows)
    assert [r["id"] for r in fit] == [1,3,5,7]
    assert {r["user"] for r in fit} == {"single"}
    assert rows[3]["user"] == "day3"
    with pytest.raises(ValueError):
        transfer.first_day(rows[:4])


def test_scoring_requires_beating_the_tied_and_wrong_person_controls(monkeypatch):
    from prime import meta_transfer as transfer
    original = transfer.panel.paired.compare
    monkeypatch.setattr(transfer.panel.paired, "compare", lambda *args: original(*args,draws=50))
    labels = ["alpha ball","blue sky","gray clouds","other one"]
    held = [{"user": str(i//2)} for i in range(4)]
    guesses = {name:[[s] for s in labels] for name in transfer.ARMS}
    for name in transfer.ARMS:
        if name != "grouped":
            guesses[name][2]=["gray"]
    summary = transfer.summarize(held, labels, guesses)
    assert summary["advance"] and summary["own_minus_donor_delta_errors"] == -1
    assert summary["comparisons"]["grouped_vs_attention"]["exact_gained"]==1
    for alternative in ("other_grouped", "zero", "tied", "attention"):
        assert not transfer.summarize(held, labels, dict(guesses, **{alternative:guesses["grouped"]}))["advance"]


def test_reject_changing_source_recipe_or_unequal_tied_factors(tmp_path):
    steps = [dict(epoch=i,loss=1.,gains=[1.]*4) for i in range(1,5)]
    data = {"plan":meta.TRAIN,"tied":steps, "grouped":steps}
    path = tmp_path / "gains.json"
    def read():
        raw = meta.prior.encode(data)
        path.write_bytes(raw)
        return meta.verify_gains(path,meta.prior.digest(raw))
    assert read()["tied"] == [1.]*4
    steps[-1]["gains"][1]=1.5
    with pytest.raises(ValueError):
        read()
    steps[-1]["gains"][1]=1.
    data["plan"]=dict(meta.TRAIN, sources=10)
    with pytest.raises(ValueError):
        read()
