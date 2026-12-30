"""Synthetic CPU checks for the budget-matched hidden-scaling study."""
from dataclasses import replace
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import sys
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import hidden_scaling as hidden, speaker_depth as depth
from test_clean_panel import video
from test_speaker_depth import Delta

nn = torch.nn


class FF(nn.Module):
    def __init__(self):
        super().__init__()
        self.w_1 = nn.Linear(2, 8)
        self.w_2 = nn.Linear(8, 2)

    def forward(self, x):
        return self.w_2(self.w_1(x).relu())


def logits(net, x):
    x = net.proj_encoder(x)
    for block in net.encoder.encoders:
        x = x + .1 * block.feed_forward_macaron(x)
        att = block.self_attn
        x = x + .05 * (att.linear_q(x) + att.linear_v(x))
        x = x + .1 * block.feed_forward(x)
    return net.decoder(x)


def objective(net, batch):
    (x, y), = batch
    return (logits(net, x) - y.float()).square().mean()


@pytest.fixture
def tiny(monkeypatch):
    torch.manual_seed(82)
    net = video()
    for block in net.encoder.encoders:
        block.feed_forward = FF()
        block.feed_forward_macaron = FF()
    net.eval().requires_grad_(False)
    monkeypatch.setitem(sys.modules, "avsr", SimpleNamespace(ProjectionAdapter=Delta, Recognizer=object))
    monkeypatch.setattr(hidden.ft, "joint_loss", objective)
    rows = []
    for i in range(4):
        x = torch.randn(5+i, 2)
        rows.append((x, torch.tensor([i+1]), x))
    return SimpleNamespace(video=net), rows


def test_real_budget_and_compact_storage(tiny):
    model, rows = tiny
    cfg = hidden.protocol()
    assert cfg["projection_parameters"] == 20480
    assert cfg["gain_parameters"] == 73728
    assert cfg["extra_parameters"] == {"ordinary":147456, "scaled":147456, "small":73728}
    counts = {}
    for arm in hidden.ARMS:
        fit = hidden.fit_compact(model, rows, arm)
        params = [v for pair in fit.lora.values() for v in pair] + list(fit.scales.values())
        assert not any(v.requires_grad for v in params)
        assert len(fit.lora) == 25 and len(fit.scales) == (24 if arm == "scaled" else 0)
        assert all(v.ndim == 1 for v in fit.scales.values())
        counts[arm] = sum(t.numel() for t in params)
    assert counts["ordinary"] == counts["scaled"] > counts["small"]


def test_rank_four_reproduces_original_optimizer_and_rank_two_initialization_matches(tiny, monkeypatch):
    model, rows = tiny
    spec = spec_from_file_location("reference", Path(hidden.__file__).with_name("personal_study.py"))
    reference = module_from_spec(spec)
    monkeypatch.setattr(sys, "path", list(sys.path))
    spec.loader.exec_module(reference)
    monkeypatch.setattr(reference.ft, "joint_loss", objective)
    recipe = ("attention", .00125, False, tuple(range(12)), 16)
    expected = reference.fit(model, rows, range(4), recipe)
    got = hidden.fit(model, rows, "ordinary")
    assert expected.keys() == got.keys() and all(torch.equal(v, got[k]) for k, v in expected.items())

    # No AdamW step. Compare every initialized factor including random down matrices.
    monkeypatch.setattr(torch.optim.AdamW, "step", lambda _: None)
    a, b = [hidden.fit_compact(model, rows, arm) for arm in ("small", "scaled")]
    assert all(torch.equal(x, y) for k in a.lora for x, y in zip(a.lora[k], b.lora[k], strict=True))
    assert all(torch.equal(x, torch.ones_like(x)) for x in b.scales.values())
    weights = hidden.materialize(model, b)
    assert all(torch.equal(w, model.video.get_parameter(k)) for k, w in weights.items())


def test_explicit_gains_agree_with_column_fold_and_restore_on_failure(tiny):
    model, rows = tiny
    net, x = model.video, rows[-1][0]
    original = {k: v.clone() for k, v in net.state_dict().items()}
    compact = hidden.fit_compact(model, rows, "scaled")
    assert all(torch.equal(v, original[k]) for k, v in net.state_dict().items())
    assert any((g != 1).any() for g in compact.scales.values())
    # Include all positions and both FF modules with strong, nonuniform gains.
    params = {k: torch.linspace(-1, 1, len(v)) * (1 + i/24)
              for i, (k, v) in enumerate(compact.scales.items())}
    compact = replace(compact, scales={k: 2 * a.sigmoid() for k, a in params.items()})
    packet = hidden.materialize(model, compact)
    assert len(packet) == 49 and all(k.endswith(".weight") for k in packet)
    encoded = {k: v for k, v in packet.items() if k != hidden.PROJECTION}
    baseline = {k: encoded[k] for k in hidden.QV}
    handles = []
    try:
        for k, a in params.items():
            layer = net.get_submodule(k.removesuffix(".weight"))
            handles.append(layer.register_forward_pre_hook(hidden._scale_input(a)))
        with depth.restore(net, baseline):
            h = net.proj_encoder.register_forward_hook(
                lambda _, inputs, out: nn.functional.linear(inputs[0], packet[hidden.PROJECTION],
                                                            net.proj_encoder.bias))
            handles.append(h)
            explicit = logits(net, x)
    finally:
        for h in handles:
            h.remove()
    with pytest.raises(RuntimeError, match="abort"):
        with depth.restore(net, encoded):
            h = net.proj_encoder.register_forward_hook(
                lambda _, inputs, out: nn.functional.linear(inputs[0], packet[hidden.PROJECTION],
                                                            net.proj_encoder.bias))
            try:
                torch.testing.assert_close(logits(net, x), explicit, atol=2e-6, rtol=2e-6)
                raise RuntimeError("abort")
            finally:
                h.remove()
    assert all(torch.equal(v, original[k]) for k, v in net.state_dict().items())
    assert not any(m._forward_hooks or m._forward_pre_hooks for m in net.modules())


def test_donor_replaces_only_gains_and_invalid_packets_fail(tiny):
    model, rows = tiny
    a = hidden.fit_compact(model, rows, "scaled")
    b = hidden.fit_compact(model, rows[::-1], "scaled")
    own = hidden.materialize(model, a)
    other = hidden.materialize(model, b)
    swap = hidden.materialize(model, a, donor=b)
    assert any(not torch.equal(own[k], other[k]) for k in hidden.FF)
    assert any(not torch.equal(own[k], other[k]) for k in hidden.QV)
    assert all(torch.equal(swap[k], own[k]) for k in a.lora)
    assert all(torch.equal(swap[k], other[k]) for k in hidden.FF)
    for donor in [a, replace(b, arm="small"), replace(b, scales={}),
                  replace(b, scales={**b.scales, hidden.FF[0]: torch.ones(8) * torch.nan})]:
        with pytest.raises(ValueError):
            hidden.materialize(model, a, donor=donor)
    with pytest.raises(ValueError):
        hidden.materialize(model, replace(a, lora=dict(a.lora, decoder=a.lora[hidden.PROJECTION])))


def test_invalid_alignment_and_failed_loss_do_not_leak_hooks(tiny, monkeypatch):
    model, rows = tiny
    x, _, _ = rows[0]
    with pytest.raises(ValueError, match="alignment"):
        hidden.fit(model, [(x, torch.ones(4, dtype=torch.long), x)], "scaled")
    before = {k: v.clone() for k, v in model.video.state_dict().items()}

    def fail(*_):
        raise RuntimeError("abandon")

    monkeypatch.setattr(hidden.ft, "joint_loss", fail)
    with pytest.raises(RuntimeError, match="abandon"):
        hidden.fit(model, rows, "scaled")
    assert not any(m._forward_hooks or m._forward_pre_hooks for m in model.video.modules())
    assert all(torch.equal(v, before[k]) for k, v in model.video.state_dict().items())
    assert all(not p.requires_grad and p.grad is None for p in model.video.parameters())
