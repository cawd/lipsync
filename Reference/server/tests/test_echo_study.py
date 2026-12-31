"""Synthetic CPU fixtures for matched training, controls and blinded decoding."""
from contextlib import nullcontext
from copy import deepcopy
import math
import random
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import echo_study as experiment

nn = torch.nn


def test_schedule_and_views_match_the_existing_augmentation():
    left, right = list(experiment.schedule()), list(experiment.schedule())
    assert len(left) == 4 and left == right
    assert all(sorted(i for i, _ in epoch) == list(range(300)) for epoch in left)
    assert experiment.protocol("f"*64)["steps"] == 200
    with pytest.raises(ValueError, match="receipt"):
        experiment.protocol("unverified")
    x = torch.arange(111*4, dtype=torch.float).reshape(111, 4)
    record = (x, torch.tensor([3]), -x)
    hidden = 0
    for i, seed in left[0]:
        (view, target), observed = experiment.augment(record, seed)
        baseline, labels = experiment.ft.augmented_record(record, random.Random(seed))
        assert torch.equal(view, baseline) and torch.equal(target, labels)
        assert 0 <= (~observed).sum() <= 4
        hidden += int((~observed).sum() > 0)
    assert 0 < hidden < 300


def test_regression_ignores_padding_and_mask_and_weights_clips_equally():
    head = nn.Linear(3, 32)
    x = torch.randn(2, 5, 3)
    masks = [torch.tensor([True, False, True]), torch.ones(5, dtype=torch.bool)]
    labels = [torch.zeros(3, 32), torch.ones(5, 32)]
    labels[0][1] = torch.nan
    x[0, [1, 3, 4]] = torch.nan
    x.requires_grad_()
    loss = experiment.regression(x, head, labels, masks, False)
    expected = []
    for row, mask, target in zip(x, masks, labels):
        y = head(nn.functional.layer_norm(row[:len(mask)][mask], (3,)))
        expected.append(nn.functional.smooth_l1_loss(y, target[mask]))
    torch.testing.assert_close(loss, sum(expected)/2)
    loss.backward()
    assert not x.grad[0, [1, 3, 4]].count_nonzero()
    assert torch.isfinite(head.weight.grad).all()
    with pytest.raises(ValueError, match="observed"):
        experiment.regression(x, head, labels, [torch.zeros_like(masks[0]), masks[1]], False)


def test_rotation_reorders_targets_in_each_unpadded_clip_before_masking():
    x = torch.randn(2, 7, 32)
    head = nn.Identity()
    masks = [torch.tensor([True, False, True, True]), torch.ones(7, dtype=torch.bool)]
    truth = [nn.functional.layer_norm(row[:len(mask)], (32,)) for row, mask in zip(x, masks)]
    rotated_back = [v.roll(-(len(v)//2), dims=0) for v in truth]
    assert experiment.regression(x, head, truth, masks, False) == 0
    assert experiment.regression(x, head, rotated_back, masks, True) == 0
    assert experiment.regression(x, head, truth, masks, True) > 0


def test_probe_is_symmetric_does_not_accumulate_and_keeps_graph():
    w = nn.Parameter(torch.tensor([1., 2.]))
    joint = w.sum()
    a = 2*joint
    b = 5*joint
    probe = experiment.calibration(joint, a, b, w)
    other = experiment.calibration(joint, b, a, w)
    assert probe["weight"] == other["weight"]
    assert probe["weight"] == pytest.approx(.25/math.sqrt((2**2+5**2)/2), rel=.001)
    assert w.grad is None
    with pytest.raises(ValueError, match="gradient"):
        experiment.calibration(joint, a*0, b, w)
    (joint + probe["weight"]*a).backward()
    torch.testing.assert_close(w.grad, torch.full_like(w, 1+2*probe["weight"]))


def test_matched_tiny_training_uses_same_probe_and_independent_streams(monkeypatch):
    # Four passes on one synthetic batch, no model, files or CUDA.
    torch.manual_seed(31)
    base = nn.Module()
    base.proj_encoder = nn.Linear(4, 8)
    base.encoder = nn.Module()
    base.encoder.encoders = nn.ModuleList(nn.Module() for _ in range(6))
    base.encoder.encoders[5].norm_final = nn.LayerNorm(8)
    base.eval()
    records = [(torch.randn(n, 4), torch.tensor([n]), torch.randn(n, 4)) for n in range(17, 23)]
    targets = [torch.randn(len(x), 32) for x, _, _ in records]
    monkeypatch.setattr(experiment, "COUNT", 6)
    monkeypatch.setattr(experiment, "STEPS", 4)
    monkeypatch.setattr(experiment.study.continuation, "training_precision", nullcontext)
    original = torch.autocast
    monkeypatch.setattr(torch, "autocast", lambda name, **kw:
                        nullcontext() if name == "cuda" else original(name, **kw))
    histories = []

    def objective(reader, batch):
        histories[-1].append([float(v.mean()) for v, _ in batch])
        x = nn.utils.rnn.pad_sequence([v for v, _ in batch], batch_first=True)
        z = reader.encoder.encoders[5].norm_final(reader.proj_encoder(x))
        return (z[:, :, 1]-.4).square().mean()

    monkeypatch.setattr(experiment.ft, "joint_loss", objective)
    probes, weights = {}, []
    for arm in experiment.ARMS[1:]:
        histories.append([])
        reader = deepcopy(base)
        probes[arm] = experiment.fit(reader, dict(reader.named_parameters()), records, targets, arm)
        assert not reader.encoder.encoders[5].norm_final._forward_hooks
        weights.append(reader.proj_encoder.weight.detach().clone())
    assert histories[0] == histories[1] == histories[2] and len(histories[0]) == 4
    assert probes["plain"] == probes["aligned"] == probes["rotated"]
    assert not torch.equal(weights[1], weights[0]) and not torch.equal(weights[2], weights[1])
    packets = {key: dict(calibration=probes.get(key)) for key in experiment.ARMS}
    experiment.verify_calibration(packets)
    packets["rotated"]["calibration"]["weight"] *= 3
    with pytest.raises(ValueError, match="Unmatched"):
        experiment.verify_calibration(packets)


def test_inference_takes_blinded_frames_only_and_keeps_failures(monkeypatch):
    rows = [dict(id="a", path="a", frames=10, role="check"),
            dict(id="b", path=None, frames=0, role="check"),
            dict(id="c", path="c", frames=8, role="check")]
    monkeypatch.setattr(experiment.few, "features", lambda reader, clips: [row["id"] for row in clips])

    def raw(reader, clips, active, updates, width):
        assert not updates and width == 6 and clips == ["c", "a"]
        return [[key] for key in clips]

    monkeypatch.setattr(experiment.few, "predict", raw)
    assert experiment.decode(None, rows) == [["a"], [""], ["c"]]
    rows[-1]["reference"] = "synthetic"
    with pytest.raises(ValueError, match="blinded"):
        experiment.decode(None, rows)


def test_transfer_summary_rejects_different_tal_order():
    packet = dict(dev=dict(groups=[i % 12 for i in range(97)], counts=[7]*15+[8]*82,
                           costs=[1]*97, scores=dict(clips=97, words=761, errors=97, exact=0)))
    data = {arm: deepcopy(packet) for arm in experiment.ARMS}
    result = experiment.dev_report(data)
    assert result["comparisons"]["aligned_vs_rotated"]["delta_errors"] == 0
    data["plain"]["dev"]["groups"].reverse()
    with pytest.raises(ValueError, match="Inconsistent"):
        experiment.dev_report(data)


def test_clock_offset_never_wraps_across_the_end():
    x = torch.randn(1, 8, 32, requires_grad=True)
    aligned = nn.functional.layer_norm(x[0,:5].detach(), (32,))
    reference = torch.cat([torch.full((3,32), float("nan")), aligned])
    mask = [torch.ones(8,dtype=torch.bool)]
    args = (x, nn.Identity(), [reference], mask)
    assert experiment.regression(*args, False, [3]).item() == 0.
    rotated = experiment.regression(*args, True, [3])
    assert rotated.item() > 0.
    rotated.backward()
    assert torch.isfinite(x.grad).all() and not x.grad[0,5:].count_nonzero()
    with pytest.raises(ValueError):
        experiment.regression(*args, True, [8])


def test_clock_provenance_distinguishes_preexisting_prior():
    recipe = experiment.protocol("a"*64)
    assert len(recipe["lag_slots"]) == 21
    assert sorted(set(recipe["lag_slots"].values())) == [1,2,3,4]
    assert recipe["version"] == 2
    assert "lag_slots" not in experiment.protocol("a"*64,prior=True)
