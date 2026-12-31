"""Synthetic CPU checks. Run from server with python -B -m pytest prime/lm_fusion_test.py."""
from copy import deepcopy
import hashlib
import io
import json
from types import SimpleNamespace
import zipfile

import pytest

torch = pytest.importorskip("torch")
from torch import nn
from torch.nn import functional as F
from prime import lm_fusion as trial


@pytest.fixture(autouse=True)
def deterministic_cpu():
    threads = torch.get_num_threads()
    torch.set_num_threads(1)
    try:
        with torch.random.fork_rng(devices=[]):
            torch.manual_seed(12)
            yield
    finally:
        torch.set_num_threads(threads)


def tiny():
    return trial.EnglishLM(vocab=15, embedding=5, dim=12, heads=3, hidden=17, layers=2).eval()


def full_prefix(model, ids):
    """Independent causal-mask calculation with all previous queries recomputed."""
    x = model.encoder.embed[0](model.embed(ids))
    norm = model.encoder.embed[1]
    x = F.layer_norm(x, (12,), norm.weight, norm.bias, 1e-5).relu()
    for layer in model.encoder.encoders:
        attention = layer.self_attn
        norm = layer.norm_mha
        y = F.layer_norm(x, (12,), norm.weight, norm.bias, 1e-12)
        q, k, v = (project(y).reshape(*ids.shape, 3, 4).transpose(1, 2)
                   for project in (attention.linear_q, attention.linear_k, attention.linear_v))
        output = F.scaled_dot_product_attention(q, k, v, is_causal=True)
        x = x + attention.linear_out(output.transpose(1, 2).reshape_as(x))
        norm = layer.norm_ff
        y = F.layer_norm(x, (12,), norm.weight, norm.bias, 1e-12)
        x = x + layer.feed_forward.w_2(layer.feed_forward.w_1(y).relu())
    norm = model.encoder.after_norm
    last = F.layer_norm(x[:, -1], (12,), norm.weight, norm.bias, 1e-12)
    return model.decoder(last).log_softmax(-1)


@torch.inference_mode()
def test_cached_language_scores_match_full_causal_prefix_after_beam_splits():
    model = tiny().double()
    ids = torch.full((3, 1), 14)
    cache = None
    for _ in range(8):
        actual, cache = model(ids[:, -1], cache)
        torch.testing.assert_close(actual, full_prefix(model, ids), rtol=1e-10, atol=1e-10)
        parents = torch.tensor([2, 0, 2])
        ids = torch.cat([ids[parents], torch.randint(2, 14, (3, 1))], dim=1)
        cache = [state[parents] for state in cache]
    with pytest.raises(ValueError):
        model(ids[:, -1], cache[:-1])


class ToyDecoder:
    def forward_one_step(self, ids, causal, memory, valid, cache):
        if cache is not None:
            assert len(cache) == 1 and torch.equal(cache[0], ids[:, :-1])
        scores = -torch.arange(15).expand(len(ids), -1).float()
        # At onset the strongest unmasked candidates are 2 and 3. At all
        # later steps EOS wins. The LM favorite 13 lacks visual support.
        scores[:, 2] = -2.9
        scores[:, 14] = 4.
        return scores.log_softmax(-1), [ids.clone()]


class ToyEncoder:
    encoders = []

    def __call__(self, features, valid):
        return features, valid


@torch.inference_mode()
def test_real_beam_applies_lm_once_per_piece_and_eos_with_unpadded_ctc():
    video = SimpleNamespace(encoder=ToyEncoder(), proj_encoder=nn.Identity(), decoder=ToyDecoder(),
                            ctc=SimpleNamespace(ctc_lo=nn.Identity()), blank=0, sos=14, eos=14)
    model = tiny()
    model.decoder.weight.zero_()
    model.decoder.bias.zero_()
    model.decoder.bias[3] = 2.
    model.decoder.bias[13] = 35.
    videos = [torch.zeros(n, 15) for n in (5, 9)]
    sequences, values = trial.beam.read(trial.with_lm(video, model), videos, 6)
    for x, paths, totals in zip(videos, sequences, values, strict=True):
        assert paths[0][0] == 3
        for path, total in zip(paths, totals, strict=True):
            piece = path[0]
            assert 2 <= piece <= 10 and path[1:] == [14, 14, 14]
            visual = video.decoder.forward_one_step(torch.tensor([[14]]), None, None, None, None)[0][0]
            language = model.decoder.bias.log_softmax(-1)
            cost = F.ctc_loss(x[:, None].log_softmax(-1), torch.tensor([piece]), [len(x)], [1])
            expected = .9 * (visual[piece] + visual[14]) - .1 * cost + .3 * (language[piece] + language[14])
            assert total == pytest.approx(expected.item(), abs=1e-5)


@torch.inference_mode()
def test_unknown_blank_and_unsupported_tokens_never_enter_the_shortlist():
    model = tiny()
    decoder = trial.FusionDecoder(ToyDecoder(), model)
    ids = torch.tensor([[14], [14]])
    scores, cache = decoder.forward_one_step(ids, None, None, None, None)
    assert torch.isfinite(scores[0]).nonzero().flatten().tolist() == list(range(2, 11))
    assert len(cache) == 3
    model.decoder.bias[3] = float("nan")
    with pytest.raises(ValueError, match="Nonfinite"):
        decoder.forward_one_step(ids, None, None, None, None)


def test_archive_pins_before_loading_and_requires_weights_only(tmp_path, monkeypatch):
    archive = tmp_path / "lm.zip"
    conf = json.dumps(trial.EXPECTED).encode()
    buffer = io.BytesIO()
    source = tiny()
    torch.save(source.state_dict(), buffer)
    weights = buffer.getvalue()
    with zipfile.ZipFile(archive, "w") as z:
        z.writestr("lm_en_subword/model.json", conf)
        z.writestr("lm_en_subword/model.pth", weights)
    monkeypatch.setattr(trial, "ARCHIVE_SIZE", archive.stat().st_size)
    real_load = torch.load
    calls = []

    def checked_load(stream, **kwargs):
        calls.append(kwargs)
        assert kwargs == dict(map_location="cpu", weights_only=True)
        return real_load(stream, **kwargs)

    monkeypatch.setattr(torch, "load", checked_load)
    with pytest.raises(ValueError, match="archive digest"):
        trial.load_lm(archive)
    monkeypatch.setattr(trial, "ARCHIVE", hashlib.sha256(archive.read_bytes()).hexdigest())
    with pytest.raises(ValueError, match="component digest"):
        trial.load_lm(archive)
    assert calls == []
    monkeypatch.setattr(trial, "CONFIG", hashlib.sha256(conf).hexdigest())
    monkeypatch.setattr(trial, "WEIGHTS", hashlib.sha256(weights).hexdigest())
    monkeypatch.setattr(trial, "EnglishLM", lambda: deepcopy(source))
    loaded = trial.load_lm(archive)
    assert not loaded.training and not any(x.requires_grad for x in loaded.parameters())
    assert len(calls) == 1
    alias = tmp_path / "alias"
    alias.symlink_to(archive)
    with pytest.raises(ValueError, match="local"):
        trial.load_lm(alias)
    assert len(calls) == 1


@pytest.mark.parametrize("bad", ["extra", "missing", "shape", "half", "nan"])
def test_state_validation_is_strict(bad):
    model = tiny()
    packet = deepcopy(model.state_dict())
    if bad == "extra":
        packet["unknown"] = torch.ones(1)
    elif bad == "missing":
        del packet["embed.weight"]
    elif bad == "shape":
        packet["decoder.bias"] = torch.zeros(1)
    elif bad == "half":
        packet["decoder.bias"] = packet["decoder.bias"].half()
    else:
        packet["decoder.bias"][0] = float("nan")
    with pytest.raises(ValueError):
        trial.verified_state(model, packet)


def test_units_explicit_ids_and_order_must_match():
    video = SimpleNamespace(blank=0, sos=5048, eos=5048, odim=5049, ctc_weight=.1)
    tokens = ["<blank>", "<unk>", *(str(i) for i in range(2, 5048)), "<eos>"]
    rows = [f"{token} {i}" for i, token in enumerate(tokens[1:-1], 1)]
    units = SimpleNamespace(read_text=lambda: "\n".join(rows))
    trial.verify_tokens(tokens, video, units)
    rows[1] = "2 3"
    with pytest.raises(ValueError):
        trial.verify_tokens(tokens, video, units)
    rows[1] = "3 2"
    with pytest.raises(ValueError):
        trial.verify_tokens(tokens, video, units)


@pytest.mark.parametrize("a,b,allowed", [
    ("go north", "go south", True), ("go now", "please go now", False),
    ("go now", "go", False), ("go north", "head south", False),
    ("do not go", "do now go", False), ("we can't", "we won't", False),
    ("meet at 10", "meet at 11", False), ("pay two", "pay ten", False),
])
def test_guard_uses_only_the_two_visual_paths(a, b, allowed):
    assert trial.guarded([a], [b]) == [b if allowed else a]


def test_dev_gate_prior_reproduction_and_conservative_tie_breaking():
    prior = dict(clips=97, words=761, errors=435, exact=5, insertions=40, marker_mismatch_clips=8)
    progress = dict(lost_exact=0, speakers_improved=5, speakers_hurt=2)
    candidate = {**prior, "errors": 425, "vs_prior": progress}
    scores = dict(prior=prior, fusion=candidate, guarded=deepcopy(candidate))
    assert trial.select(scores) == "guarded"
    scores["fusion"]["errors"] = 421
    assert trial.select(scores) == "fusion"
    scores["fusion"]["vs_prior"]["lost_exact"] = 1
    assert trial.select(scores) == "guarded"
    for key, value in [("insertions", 41), ("errors", 435), ("exact", 4), ("marker_mismatch_clips", 9)]:
        loser = {**scores, "guarded": {**scores["guarded"], key: value}}
        assert trial.select(loser) is None
    scores["guarded"]["vs_prior"]["speakers_hurt"] = 5
    assert trial.select(scores) is None
    prior["errors"] = 434
    with pytest.raises(ValueError):
        trial.select(scores)


def test_metrics_match_attention_eval_and_count_regressions():
    data = SimpleNamespace(refs=["a b", "c d e", "not two"], groups=[1, 2, 1], counts=[2, 3, 2])
    prior = [["a b"], ["a b", "c d e"], ["not two"]]
    fused = [["a b a"], ["c d e"], ["not three"]]
    previous, costs = trial.describe(data, prior)
    result, _ = trial.describe(data, fused, (prior, costs))
    for report, predictions in ((previous, prior), (result, fused)):
        for key, value in trial.beam.summarize([(None, data.refs)], predictions).items():
            assert report[key] == value
    assert result["vs_prior"]["lost_exact"] == 2
    assert result["vs_prior"]["marker_changes"] == 1
    assert result["vs_prior"]["improved"] == 1
    assert result["vs_prior"]["hurt"] == 2
    assert result["insertions"] == 1


def test_cohort_drops_all_targets_and_checks_identity_before_frontend(tmp_path, monkeypatch):
    manifest = [dict(id=f"TaL80_{i % 12}ma_{i}_sil", reference="word " * (7 if i < 15 else 8))
                for i in range(97)]
    rows = [(5 + i % 4, tmp_path / (row["id"] + ".gray"), i, torch.tensor([1234]))
            for i, row in enumerate(manifest)]
    (tmp_path / "manifest.json").write_text(json.dumps(manifest))
    calls = []

    def frontend(video, chunk, device):
        assert all(target is None for _, _, _, target in chunk)
        calls.extend(row[2] for row in chunk)
        return torch.zeros(len(chunk), 8, 2)

    monkeypatch.setattr(trial.public, "checked_folder", lambda split: tmp_path)
    monkeypatch.setattr(trial.ft, "frontend", frontend)
    monkeypatch.setattr(trial.ft, "dataset", lambda *args: (rows, "changed"))
    model = SimpleNamespace(video=object())
    with pytest.raises(ValueError):
        trial.cohort(model, "dev")
    assert not calls
    monkeypatch.setattr(trial.ft, "dataset", lambda *args: (rows, trial.paired.SPLIT))
    data = trial.cohort(model, "dev")
    assert calls == sorted(range(97), key=lambda i: i % 4)
    assert data.refs == [manifest[i]["reference"] for i in calls]
    assert not any(refs for batch, refs in data.inputs)
    assert all(target is None for batch, _ in data.inputs for _, target in batch)
    assert [len(x) for batch, _ in data.inputs for x, _ in batch] == [rows[i][0] for i in calls]


@pytest.mark.parametrize("winner,regression", [(None, True), ("fusion", False), ("guarded", True)])
def test_regression_opens_only_after_passing_dev_and_explicit_flag(tmp_path, monkeypatch, winner, regression):
    order = []

    def compare(model, lm, split, selected=None):
        order.append((split, selected))
        return winner

    monkeypatch.setattr(torch, "set_num_interop_threads", lambda count: None)
    monkeypatch.setattr(torch.cuda, "is_available", lambda: True)
    monkeypatch.setattr(trial, "OUT", tmp_path / "out")
    monkeypatch.setattr(trial, "load_lm", lambda path: SimpleNamespace(cuda=lambda: object()))
    monkeypatch.setattr(trial, "visual_model", object)
    monkeypatch.setattr(trial, "compare", compare)
    trial.main(regression)
    assert order == [("dev", None)] + ([("test", winner)] if regression and winner else [])
    with pytest.raises(ValueError, match="fresh"):
        trial.main(regression)
