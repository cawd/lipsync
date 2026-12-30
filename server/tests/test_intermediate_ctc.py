import json
from pathlib import Path
import random
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from torch import nn
from prime import intermediate_ctc as trial


class TinyBlock(nn.Module):
    def __init__(self):
        super().__init__()
        self.layer = nn.Linear(4, 4)
        self.conv_module = nn.Module()
        self.conv_module.depthwise_conv = nn.Identity()
        self.calls = 0

    def forward(self, states, mask):
        self.calls += 1
        x = states[0] if isinstance(states, tuple) else states
        z = self.conv_module.depthwise_conv(self.layer(x).transpose(1, 2))
        y = x + .2 * z.transpose(1, 2)
        return ((y, states[1]) if isinstance(states, tuple) else y), mask


class TinyEncoder(nn.Module):
    def __init__(self, positions, normalize):
        super().__init__()
        self.positions, self.normalize_before = positions, normalize
        self.after_norm = nn.LayerNorm(4)
        self.encoders = nn.ModuleList(TinyBlock() for _ in range(12))

    def forward(self, x, mask):
        states = (x, x.new_full((1, 1, 4), 99.)) if self.positions else x
        for block in self.encoders:
            states, mask = block(states, mask)
        y = states[0] if self.positions else states
        return (self.after_norm(y) if self.normalize_before else y), mask


class TinyDecoder(nn.Module):
    def __init__(self):
        super().__init__()
        self.classifier = nn.Linear(4, 6)

    def forward(self, inputs, causal, encoded, valid):
        x = encoded.masked_fill(~valid.transpose(1, 2), 0.).sum(1, keepdim=True)
        return self.classifier(x).expand(-1, inputs.size(1), -1), causal


def fixture(positions=True, normalize=True):
    with torch.random.fork_rng(devices=[]):
        torch.manual_seed(13)
        video = nn.Module()
        video.proj_encoder = nn.Linear(3, 4)
        video.encoder = TinyEncoder(positions, normalize)
        video.decoder = TinyDecoder()
        video.ctc = nn.Module()
        video.ctc.ctc_lo = nn.Linear(4, 6)
        video.criterion = SimpleNamespace(smoothing=.1)
        video.odim, video.blank, video.sos, video.eos = 6, 4, 5, 5
        video.ignore_id, video.ctc_weight = -1, .1
        params = trial.ft.configure(video, SimpleNamespace(layers=list(range(12)), train_projection=True))
        batch = [(torch.randn(7, 3), torch.tensor([1, 1, 2])), (torch.randn(4, 3), torch.tensor([0]))]
    return video, params, batch


@pytest.mark.parametrize("positions,normalize", [(True, True), (False, False)])
def test_zero_share_matches_stock_logits_loss_and_every_gradient(positions, normalize):
    video, params, batch = fixture(positions, normalize)
    logits = []
    handle = video.ctc.ctc_lo.register_forward_hook(lambda m, xs, y: logits.append(y.detach()))
    try:
        control = trial.ft.joint_loss(video, batch)
        control.backward()
        gradients = {k: p.grad.clone() for k, p in params.items() if p.grad is not None}
        video.zero_grad(set_to_none=True)
        zero = trial.objective(video, batch, share=0.)
        zero.backward()
    finally:
        handle.remove()
    assert len(logits) == 3
    torch.testing.assert_close(logits[0], logits[1], rtol=0, atol=0)
    torch.testing.assert_close(control, zero, rtol=0, atol=0)
    for key, p in params.items():
        if key in gradients:
            torch.testing.assert_close(gradients[key], p.grad, rtol=0, atol=0)
        else:
            assert p.grad is None
    assert all(block.calls == 2 for block in video.encoder.encoders)
    assert all(p.grad is None for p in [*video.ctc.parameters(), *video.decoder.parameters()])


def test_balanced_source_cost_and_gradient_weight_clips_before_batch_mean():
    video, params, batch = fixture()
    weights = trial.ft.source_weights(455, 2080)
    assert weights[0] * 455 == pytest.approx(2535 / 2)
    assert weights[1] * 2080 == pytest.approx(2535 / 2)
    expected = sum(w * trial.ft.joint_loss(video, [row]) for row, w in zip(batch, weights)) / 2
    expected.backward()
    gradients = {k: p.grad.clone() for k, p in params.items() if p.grad is not None}
    video.zero_grad(set_to_none=True)
    combined = trial.ft.joint_loss(video, batch, weights=weights)
    torch.testing.assert_close(combined, expected)
    combined.backward()
    for k, grad in gradients.items():
        torch.testing.assert_close(params[k].grad, grad)
    for bad in ([1.], [0., 1.], [1., float('nan')]):
        with pytest.raises(ValueError, match="weights"):
            trial.ft.joint_loss(video, batch, weights=bad)
    with pytest.raises(ValueError, match="Empty"):
        trial.ft.source_weights(50, 0)


def test_cost_uses_shared_norm_unpadded_lengths_repeats_and_per_item_denominators():
    video, _, batch = fixture()
    control = trial.ft.joint_loss(video, batch)
    mixed = trial.objective(video, batch)
    corrections = []
    for features, labels in batch:
        valid = torch.ones((1, 1, len(features)), dtype=torch.bool)
        states = video.proj_encoder(features[None])
        costs = []
        for i, block in enumerate(video.encoder.encoders, 1):
            states, _ = block(states, valid)
            if i in (6, 12):
                x = video.ctc.ctc_lo(video.encoder.after_norm(states)).log_softmax(-1)
                costs.append(nn.functional.ctc_loss(x.transpose(0, 1), labels,
                             [len(features)], [len(labels)], blank=4, reduction="sum"))
        corrections.append((costs[0]-costs[1]) / len(labels))
    torch.testing.assert_close(mixed, control + .03 * torch.stack(corrections).mean())
    with pytest.raises(ValueError):
        trial.objective(video, batch, share=float("nan"))


def test_midpoint_ctc_alone_reaches_only_projection_first_six_and_final_norm():
    video, _, batch = fixture()
    x, labels = batch[0]
    mask = torch.ones((1, 1, len(x)), dtype=torch.bool)
    _, middle = trial.encode(video, x[None], mask)
    logits = video.ctc.ctc_lo(middle).bfloat16()
    cost = trial.ctc_cost(logits, labels, torch.tensor([len(x)]), torch.tensor([len(labels)]), video.blank)
    assert cost.dtype == torch.float32
    cost.sum().backward()
    for layer in (video.proj_encoder, *video.encoder.encoders[:6], video.encoder.after_norm):
        assert all(p.grad.isfinite().all() and p.grad.abs().sum() > 0 for p in layer.parameters())
    for layer in (*video.encoder.encoders[6:], video.decoder, video.ctc):
        assert all(p.grad is None for p in layer.parameters())
    assert all(block.calls == 1 for block in video.encoder.encoders)


def test_forward_failure_removes_capture_and_padding_hooks():
    video, _, batch = fixture()

    def fail(*_):
        raise RuntimeError("synthetic failure")

    hook = video.encoder.encoders[8].register_forward_hook(fail)
    try:
        with pytest.raises(RuntimeError, match="synthetic failure"):
            trial.objective(video, batch)
    finally:
        hook.remove()
    assert not video.encoder.encoders[5]._forward_hooks
    assert all(not b.conv_module.depthwise_conv._forward_pre_hooks for b in video.encoder.encoders)
    assert trial.objective(video, batch).isfinite()
    assert not video.encoder.encoders[5]._forward_hooks


def test_five_pass_schedule_is_paired_and_matches_in_place_finetune_shuffle():
    image = torch.arange(20.)[:, None]
    records = [(image, i, -image) for i in range(555)]
    original = list(records)
    order, views = random.Random(42), random.Random(43)
    first, second = trial.batches(records, 42), trial.batches(records, 42)
    for epoch in range(1, 6):
        order.shuffle(original)
        for offset in range(0, 555, 6):
            e1, a = next(first)
            e2, b = next(second)
            assert e1 == e2 == epoch
            expected = [trial.ft.augmented_record(row, views) for row in original[offset:offset+6]]
            assert len(expected) == (3 if offset == 552 else 6)
            for (x, i), (y, j), (z, k) in zip(a, b, expected, strict=True):
                assert i == j == k and torch.equal(x, z) and torch.equal(y, z)
    assert list(first) == list(second) == []
    assert [i for _, i, _ in records] == list(range(555))
    assert trial.RECIPE["updates"] == 465


def scores(candidate=434, exact=5, control=444):
    return {name: dict(words=761, clips=97, errors=errors, exact=n)
            for name, errors, n in [("prior", 435, 5), ("control", control, 6), ("midpoint", candidate, exact)]}


def test_gate_requires_complete_clean_replicated_comparison():
    assert trial.qualifies(scores())
    for result in (scores(435), scores(430, 4), scores(433, 5, 433), scores(434, 6, 432)):
        assert not trial.qualifies(result)
    for key, change in [("prior", dict(exact=4)), ("midpoint", dict(clips=96)),
                        ("control", dict(words=760)), ("midpoint", dict(errors=-1))]:
        result = scores()
        result[key].update(change)
        with pytest.raises(ValueError):
            trial.qualifies(result)
    first = dict(seed=42, scores=scores())
    assert not trial.confirmed([first])
    assert not trial.confirmed([first, first])
    assert not trial.confirmed([first, dict(seed=43, scores=scores(436))])
    assert trial.confirmed([first, dict(seed=43, scores=scores(420))])


def test_concentration_diagnostic_is_anonymous():
    data = SimpleNamespace(groups=["person-one", "person-one", "person-two"], counts=[8, 6, 3])
    comparison = trial.compare(data, [4, 5, 1], [1, 1, 2])
    assert comparison["speaker_deltas_sorted"] == [-7, 1]
    assert comparison["worst_delta_without_one_speaker"] == 1
    assert "person-" not in json.dumps(comparison)


def test_beam_decodes_unlabeled_inputs_in_stable_frame_order(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    folder = Path("dev")
    folder.mkdir()
    rows = []
    for i in range(97):
        key = f"TaL80_{i % 12:02}fi_{i:03}_sil"
        (folder / (key + ".gray")).write_bytes(bytes(1 + i % 3))
        rows.append(dict(id=key, reference=str(i) + " quiet" * (7 if i < 82 else 6)))
    (folder / "manifest.json").write_text(json.dumps(rows))
    order = sorted(range(97), key=lambda i: i % 3)
    references = [rows[i]["reference"] for i in order]
    items = [(torch.tensor([i]), torch.tensor([99])) for i in order]

    def cache(options, _):
        assert options.data == folder and options.batch_size == 6
        return [(items, references)], trial.paired.SPLIT

    def predict(_, inputs, width):
        assert width == 6
        (batch, labels), = inputs
        assert labels == [] and all(y is None for _, y in batch)
        assert [x.item() for x, _ in batch] == order
        return [[str(x.item())] for x, _ in batch]

    monkeypatch.setattr(trial, "public", SimpleNamespace(
        checked_folder=Path, TEST="unused", log=lambda *args, **kwargs: None))
    ev = SimpleNamespace(cache_data=cache, words=trial.beam.ev.words)
    monkeypatch.setattr(trial, "beam", SimpleNamespace(ev=ev, predict=predict))
    trial.OUT.mkdir()
    data = trial.evaluation_set(None, "dev")
    scores, errors = trial.score(None, data, "control")
    assert scores["words"] == 761 and sum(errors) == scores["deletions"] == 761 - 97
    predictions = json.loads((trial.OUT / "control.pred").read_bytes())
    assert predictions == [dict(id=rows[i]["id"], text=str(i)) for i in order]
    references.reverse()
    with pytest.raises(ValueError, match="misaligned"):
        trial.evaluation_set(None, "dev")


@pytest.mark.parametrize("first,repeat,winner", [(435, None, None), (432, 435, None), (433, 425, "midpoint")])
def test_pipeline_preserves_first_seed_and_blocks_regression_on_failure(
        tmp_path, monkeypatch, first, repeat, winner):
    monkeypatch.chdir(tmp_path)
    video, params, _ = fixture()
    model = SimpleNamespace(video=video)
    initial = {k: p.detach().clone() for k, p in params.items()}
    torch.save(dict(weights=initial), "prior.pt")
    calls = []

    def fake_fit(net, trainable, records, seed, arm):
        calls.append((seed, arm))
        with torch.no_grad():
            for key, p in trainable.items():
                assert torch.equal(p, initial[key])
                p.fill_(seed if arm == "midpoint" else -seed)

    def fake_score(model, data, name):
        if name != "prior":
            expected = 43 if name.endswith("-43") else 42
            if name.startswith("control"):
                expected = -expected
            assert all((p == expected).all() for p in params.values())
        return scores(repeat if name.endswith("-43") else first)[name.split("-")[0]], []

    def dev_only(_, split):
        assert split == "dev"
        return object()

    monkeypatch.setattr(trial, "cache_train", lambda _: [])
    monkeypatch.setattr(trial, "fit", fake_fit)
    monkeypatch.setattr(trial, "evaluation_set", dev_only)
    monkeypatch.setattr(trial, "score", fake_score)
    monkeypatch.setattr(trial, "compare", lambda *_: {})
    assert trial.pilot(model, params, "fake") == winner
    assert calls == [(seed, arm) for seed in ([42] if repeat is None else [42, 43])
                     for arm in ("control", "midpoint")]
    report = json.loads((trial.OUT / "decision.json").read_bytes())
    assert report["winner"] == winner
    if not winner:
        assert report["sha256"] is None and not (trial.OUT / "midpoint.pt").exists()
        with pytest.raises(ValueError, match="confirmed"):
            trial.regression(model, params)
    else:
        path, digest = trial.selected()
        assert digest == report["sha256"]
        packet = torch.load(path, weights_only=True, map_location="cpu")
        assert packet["seed"] == 42 and all((p == 42).all() for p in packet["weights"].values())
        Path(path).write_bytes(b"changed")
        with pytest.raises(ValueError, match="confirmed"):
            trial.selected()
