"""Synthetic CPU tests only. No models, media or reference files required."""
from itertools import product
import json
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from torch import nn
from prime import token_memory as memory


@pytest.mark.parametrize("target", [[2], [2, 3], [2, 2], [3, 2, 3]])
def test_ctc_occurrence_posterior_matches_exhaustive_paths(target):
    logits = torch.arange(20).reshape(5, 4).float().cos()
    logp = logits.log_softmax(-1)
    occupancy = torch.zeros(len(logp), len(target))
    normalizer = 0.
    for path in product(range(4), repeat=5):
        labels, frames = [], []
        for i, token in enumerate(path):
            if token:
                if not i or path[i-1] != token:
                    labels.append(token)
                frames.append((i, len(labels)-1))
        if labels == target:
            probability = logp[torch.arange(5), list(path)].sum().exp()
            normalizer += probability
            for t, j in frames:
                occupancy[t, j] += probability
    actual = memory.align(logp, torch.tensor(target))
    torch.testing.assert_close(actual, occupancy/normalizer)
    assert (actual.sum(0) >= 1-1e-6).all()


def test_forced_repeat_requires_blank_and_timing_uncertainty_reduces_confidence():
    p = torch.tensor([[.3, .1, .6], [.3, .1, .6], [.3, .1, .6]])
    x = torch.tensor([[1., 0.], [3., 0.], [5., 0.]])
    keys, reliability = memory.pool(x, p.log(), torch.tensor([2, 2]))
    torch.testing.assert_close(keys, x[[0, 2]])
    torch.testing.assert_close(reliability, torch.full((2,), .6**.5))
    center, diffuse = memory.pool(x, p.log(), torch.tensor([2]))
    torch.testing.assert_close(center, x[1:2])
    assert 0 < diffuse.item() < reliability[0]
    for target in ([2, 2, 2], [0, 2], [5]):
        with pytest.raises(ValueError):
            memory.align(p.log(), torch.tensor(target))
    with pytest.raises(ValueError, match="finite"):
        memory.align(torch.full_like(p, -torch.inf), torch.tensor([2]))


def test_memory_filters_special_symbols_and_derives_threshold_from_other_clips():
    points = torch.tensor([[1., 0.], [0., 1.], [0., -1.], [-1., 0.], [99., 99.], [-66., 0.]])
    labels = torch.tensor([2, 3, 2, 4, 1, 7])
    source = torch.tensor([0, 0, 1, 1, 1, 1])
    bank = memory.make_bank(points, labels, torch.ones(6), source, 7)
    assert bank.labels.tolist() == [2, 3, 2, 4]
    assert bank.shuffled.sort().values.tolist() == [2, 2, 3, 4]
    assert bank.threshold.item() == pytest.approx(memory.MIN_SIM)
    assert torch.equal(bank.center, torch.zeros(2))
    with pytest.raises(ValueError):
        memory.make_bank(points, labels, torch.ones(6), source*0, 7)
    with pytest.raises(ValueError):
        memory.make_bank(points, labels, torch.full((6,), float("nan")), source, 7)


def small_bank():
    return memory.Bank(torch.zeros(2), torch.eye(2), torch.tensor([1., .5]),
                       torch.tensor([2, 3]), torch.tensor([3, 2]), torch.tensor(.3))


def test_sparse_bonus_is_normalized_bounded_and_zero_on_padding_or_weak_matches():
    x = torch.tensor([[[1., 0.], [0., 1.], [1., 0.], [1., 0.], [-1., 0.], [1., 0.]]])
    p = torch.tensor([[[.2, .1, .3, .3, .1]] * 6])
    p[0, 2] = torch.tensor([.96, .003, .02, .015, .002])
    p[0, 3] = torch.tensor([.4, .1, .001, .2, .299])
    valid = torch.tensor([[True]*5 + [False]])
    first, shuffled = memory.retrieve(x, valid, p.log(), small_bank())
    name, edited, bonus, _ = first
    assert name == "memory" and shuffled[0] == "shuffled"
    assert bonus[0].tolist() == pytest.approx([1.5, .75, 0., 0., 0., 0.])
    assert shuffled[2][0, 3] > 0
    assert torch.equal(edited[0, 2:], p.log()[0, 2:])
    torch.testing.assert_close(edited.exp().sum(-1), torch.ones(1, 6))
    expected = p.log()
    expected[0, 0, 2] += memory.MAX_BONUS
    expected[0, 1, 3] += memory.MAX_BONUS/2
    torch.testing.assert_close(edited, expected.log_softmax(-1))


def test_plausibility_gate_rejects_below_top_eight_even_at_high_similarity():
    p = torch.full((1, 1, 15), .07)
    p[0, 0, 2] = .02
    first, _ = memory.retrieve(torch.tensor([[[1., 0.]]]), torch.tensor([[True]]), p.log(), small_bank())
    assert first[2].item() == 0


class PassThrough(nn.Module):
    def __init__(self):
        super().__init__()
        self.encoders = nn.ModuleList()

    def forward(self, x, valid):
        return x, valid


class ToyDecoder:
    def __init__(self):
        self.calls = 0

    def forward_one_step(self, ids, causal, memory, valid, cache):
        self.calls += 1
        y = torch.zeros(len(ids), 8)
        if ids.size(1) == 1:
            y[:, 3] = .02
        else:
            y[:, -1] = 30.
        return y.log_softmax(-1), []


def toy_reader():
    linear = nn.Linear(2, 2, bias=False)
    head = nn.Linear(2, 8)
    with torch.no_grad():
        linear.weight.zero_()
        head.weight.zero_()
        head.bias.zero_()
    video = SimpleNamespace(encoder=PassThrough(), proj_encoder=linear, sos=7, eos=7, blank=0,
                            decoder=ToyDecoder(), ctc=SimpleNamespace(ctc_lo=head))
    return SimpleNamespace(video=video, tokens=["<blank>", "<unk>", "▁two", "▁three",
                                               "▁four", "▁five", "▁six", "<eos>"])


@torch.inference_mode()
def test_identical_control_to_few_predict_for_a_single_six_path_decoder_run():
    model = toy_reader()
    clips = {"first": torch.tensor([[1., 0.]] * 5), "second": torch.tensor([[0., 1.]] * 7)}
    rows = [dict(path=path, user="u") for path in clips]
    original = memory.few.predict(model, clips, rows, {"u": torch.eye(2)}, 6)
    calls = model.video.decoder.calls
    outputs, stats = memory.read_batch(model, list(clips.values()), torch.eye(2), small_bank())
    assert outputs["projection"] == original
    assert model.video.decoder.calls == 2*calls
    assert not model.video.proj_encoder._forward_hooks
    assert not model.video.proj_encoder.weight.any()
    assert [out[0] for out in outputs["projection"]] == ["three", "three"]
    assert [out[0] for out in outputs["memory"]] == ["two", "three"]
    assert stats["memory"]["bonus_frames"] == 12 and stats["memory"]["bonus_clips"] == 2
    assert stats["memory"]["winner_changed_clips"] == 1
    assert stats["memory"]["margin_changed_clips"] == 2
    assert stats["memory"]["evidence_changed_clips"] == 2
    assert stats["memory"]["score_changed_clips"] == 2
    bank = small_bank()._replace(quality=torch.zeros(2))
    inert, counts = memory.read_batch(model, list(clips.values()), torch.eye(2), bank)
    assert all(choices == original for choices in inert.values())
    assert all(not any(stats.values()) for stats in counts.values())


def test_common_normalizer_is_distinct_from_changes_in_candidate_evidence():
    scores = torch.tensor([[-1., -2., -torch.inf]])
    delta = memory.changes(scores, scores-.03, torch.ones(1, 2), torch.tensor([[.1, .2]]),
                           [["a", "b"]], [["a", "b"]])
    assert delta["bonus_clips"] == delta["score_changed_clips"] == 1
    assert not delta["evidence_changed_clips"] and not delta["margin_changed_clips"]
    assert not delta["winner_changed_clips"]


def test_blind_boundary_before_features_and_hook_cleanup_on_exception(monkeypatch):
    with pytest.raises(ValueError, match="blinded"):
        memory.decode(None, [dict(role="check", reference="forbidden")]*200, None, None)
    with pytest.raises(ValueError, match="support"):
        memory.build(None, None, {}, [dict(role="check")]*24)

    def fail(*args):
        raise RuntimeError("synthetic failure")

    video = toy_reader().video
    monkeypatch.setattr(memory, "ft", SimpleNamespace(encode=fail))
    with pytest.raises(RuntimeError, match="synthetic failure"):
        memory.encode(video, [torch.ones(3, 2)], torch.eye(2))
    assert not video.proj_encoder._forward_hooks


def test_anonymous_packet_counts_failures_and_rejects_mismatched_diagnostics(monkeypatch, tmp_path):
    held = [dict(id=str(i), path=f"track-{i}", frames=5+i%3, role="check", session=17+i//50)
            for i in range(200)]
    held[61].update(path=None, frames=0)
    tensors = {r["path"]: torch.tensor([[1., 0.]] * r["frames"]) for r in held if r["path"]}
    monkeypatch.setattr(memory, "few", SimpleNamespace(features=lambda *_: tensors))
    predictions, diagnostics = memory.decode(toy_reader(), held, torch.eye(2), small_bank())
    assert all(predictions[arm][61] == [""] for arm in memory.ARMS)
    assert diagnostics["tracked"] == 199
    assert diagnostics["memory"]["bonus_frames"] == sum(r["frames"] for r in held)
    assert diagnostics["memory"]["winner_changed_clips"] == 199
    bank = dict(occurrences=100, distinct_tokens=70, mean_reliability=.5, cosine_threshold=.25,
                shuffled_same_token=2, fp16_key_bytes=2*768*100)
    packet = dict(protocol=memory.protocol(False), predictions=predictions, bank=bank,
                  diagnostics=dict(predictions=diagnostics))
    memory.validate_stats(packet, held, None)
    packet["bank"]["text"] = "sensitive"
    with pytest.raises(ValueError, match="statistics"):
        memory.validate_stats(packet, held, None)
    del packet["bank"]["text"]
    diagnostics["memory"]["winner_changed_clips"] -= 1
    with pytest.raises(ValueError, match="disagree"):
        memory.validate_stats(packet, held, None)
    diagnostics["memory"]["winner_changed_clips"] += 1
    baseline = dict(protocol=memory.session.protocol(memory.low.INDEX),
                    predictions=dict(unique24_raw=predictions["projection"]))
    path, control = tmp_path / "blind.json", tmp_path / "control.json"
    path.write_text(json.dumps(packet))
    control.write_text(json.dumps(baseline))
    refs = ["synthetic answer" for _ in held]
    monkeypatch.setattr(memory, "session", SimpleNamespace(
        read=lambda *_: held, split=lambda r: ([], r), validate=memory.session.validate,
        protocol=memory.session.protocol, reference_sets=lambda *_: (refs, list(range(0, 200, 5))),
        summarize=memory.session.summarize))
    result = memory.score(tmp_path, path, control=control)
    assert result["ordered_control_verified"] and not result["selection"]
    assert result["all"]["failures"] == 1 and result["short"]["clips"] == 40
    assert all(x not in json.dumps(result) for x in ["synthetic answer", "track-", "three"])
    baseline["predictions"]["unique24_raw"][0] = ["changed"]
    control.write_text(json.dumps(baseline))
    with pytest.raises(ValueError, match="Historical"):
        memory.score(tmp_path, path, control=control)


def test_continued_cohort_order_and_session_pairing(monkeypatch, tmp_path):
    rows = [dict(id=f"key-{i}", path=str(i), session=i%26) for i in range(300)]
    refs = [dict(id=r["id"], reference="synthetic " * (5+i%6)) for i, r in enumerate(rows)]
    predictions = {a: [[r["reference"]] for r in refs] for a in memory.ARMS}
    predictions["memory"][0] = [""]
    monkeypatch.setattr(memory, "low", SimpleNamespace(extra_rows=lambda _: rows, MANIFEST="test"))
    monkeypatch.setattr(memory, "session", SimpleNamespace(
        read=lambda *_: refs, validate=memory.session.validate))
    report = memory.extra_score(tmp_path, predictions)
    assert report["all"]["scores"]["memory"]["errors"] == 5
    assert report["short"]["scores"]["projection"]["exact"] == 200
    assert report["short"]["comparisons"]["memory_vs_projection"]["sessions_hurt"] == 1
    assert "synthetic" not in json.dumps(report)
    refs.reverse()
    with pytest.raises(ValueError, match="order"):
        memory.extra_score(tmp_path, predictions)
