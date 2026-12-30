"""Synthetic CPU trials only. No USR assets, network, or public videos."""
import hashlib
import json
import math
from pathlib import Path
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from torch import nn
from prime import usr_adapt as adapt
from prime import usr_model


def miniature():
    with torch.random.fork_rng(devices=[]):
        torch.manual_seed(123)
        model = nn.Module()
        model.encoder = nn.Module()
        model.encoder.linear_v = nn.Linear(4, 8)
        model.encoder.encoders = nn.ModuleList(usr_model.EncoderLayer(8, 2) for _ in range(2))
        model.encoder.after_norm = usr_model.norm(8)
        model.encoder.frontend_v = nn.Sequential(nn.Flatten(2), nn.Linear(88*88, 4))
        model.decoder = usr_model.Decoder(8, 2, 2, 12)
        model.ctc_v = nn.Module()
        model.ctc_v.ctc_lo = nn.Linear(8, 12)
        batch = [(torch.randn(8, 4), torch.tensor([2, 2, 5])),
                 (torch.randn(5, 4), torch.tensor([8]))]
    adapt.configure(model)
    return model, batch


def test_tokenizer_recovers_word_boundaries_and_maximum_scoring_path():
    # Construct only the units needed for the synthetic parity probe.
    tokens = [f"unused{i}" for i in range(1049)]
    for i, letter in enumerate("ABCDEFGHIJKLNOPQRSTUVWXYZ", 500):
        tokens[i] = letter
    for i, s in [(0, "<blank>"), (1, "<unk>"), (2, "'"), (1048, "<eos>"), (580, "▁I"),
                 (170, "M"), (803, "▁QU"), (126, "ICK"), (294, "▁ANY"), (175, "MO"),
                 (208, "RE"), (100, "▁ABCDEFGHIJKL"), (90, "▁")]:
        tokens[i] = s
    ids = adapt.vocabulary(tokens)
    assert adapt.encode_text("I’m... ANYMORE?", ids) == [580, 2, 170, 294, 175, 208]
    assert adapt.best([[(0, 1)], [(0, 2), (1, 3)]], [0, -1, -10, -2]) == (1, 3)
    with pytest.raises(ValueError):
        adapt.encode_text(" ?", ids)
    tokens[2] = tokens[0]
    with pytest.raises(ValueError):
        adapt.vocabulary(tokens)


def test_batched_relative_attention_matches_unpadded_usr_at_both_lengths():
    model, batch = miniature()
    x = nn.utils.rnn.pad_sequence([item for item, _ in batch], batch_first=True, padding_value=-321.)
    valid = torch.arange(8)[None, :] < torch.tensor([8, 5])[:, None]
    result = adapt.encode(model.encoder, x, valid[:, None, None, :])
    for i, (features, _) in enumerate(batch):
        y = model.encoder.linear_v(features[None])*math.sqrt(8)
        n = len(features)
        pos = usr_model.sinusoids(torch.arange(n-1, -n, -1), 8)[None]
        for layer in model.encoder.encoders:
            y = layer(y, pos)
        torch.testing.assert_close(result[i, :n], model.encoder.after_norm(y)[0])


def test_teacher_forcing_matches_original_incremental_decoder_for_every_prefix():
    model, batch = miniature()
    memory = torch.arange(2*8*8, dtype=torch.float32).reshape(2, 8, 8).cos()
    memory[1, 5:] = 30.
    valid = (torch.arange(8)[None, :] < torch.tensor([8, 5])[:, None])[:, None, None, :]
    ids = torch.tensor([[11, 2, 2, 5], [11, 8, 11, 11]])
    batched = adapt.decode(model.decoder, memory, valid, ids).log_softmax(-1)
    for i, (frames, labels) in enumerate(batch):
        step = model.decoder.bind(memory[i:i+1, :len(frames)])
        cache = None
        for j in range(len(labels)+1):
            standalone, cache = step(ids[i:i+1, :j+1], cache)
            torch.testing.assert_close(batched[i, j], standalone[0], atol=1e-6, rtol=1e-5)


def test_per_clip_ctc_attention_and_gradients_use_only_visual_encoder():
    model, batch = miniature()
    mixed = adapt.objective(model, batch)
    independent = torch.stack([adapt.objective(model, [row]) for row in batch]).mean()
    torch.testing.assert_close(mixed, independent)
    mixed.backward()
    for name, p in model.named_parameters():
        if name.startswith(("encoder.linear_v.", "encoder.encoders.", "encoder.after_norm.")):
            assert p.requires_grad and p.grad is not None and p.grad.isfinite().all()
        else:
            assert not p.requires_grad and p.grad is None
    assert model.encoder.linear_v.weight.grad.abs().sum() > 0
    assert not model.training


def test_bf16_autocast_keeps_loss_fp32_and_gradients_finite():
    model, batch = miniature()
    with torch.autocast("cpu", dtype=torch.bfloat16):
        loss = adapt.objective(model, batch)
    assert loss.dtype == torch.float32 and loss.isfinite()
    loss.backward()
    assert all(p.grad.isfinite().all() for p in model.parameters() if p.requires_grad)


def test_frame_budgets_no_drops_and_full_cpu_loop_on_two_synthetic_clips(tmp_path):
    items = [(n, n) for n in [60]*19 + [211, 273, 301, 322, 366, 375]]
    batches = list(adapt.groups(items))
    assert all(len(group) <= adapt.BATCH and len(group)*group[-1][0] <= adapt.FRAMES for group in batches)
    assert [item for group in batches for item in group] == items
    model, batch = miniature()
    rows = []
    for i, (x, y) in enumerate(reversed(batch)):
        raw = bytes([i*33+80]) * (len(x)*88*88)
        path = tmp_path/f"{i}.gray"
        path.write_bytes(raw)
        rows.append((len(x), path, hashlib.sha256(raw).digest(), y))
    with pytest.raises(TimeoutError):
        adapt.fit(model, rows, -1.)
    before = model.encoder.linear_v.weight.detach().clone()
    params, steps = adapt.fit(model, rows, math.inf)
    assert "encoder.linear_v.weight" in params and steps == 5
    assert not torch.equal(before, model.encoder.linear_v.weight)
    assert not any(p.requires_grad for p in model.parameters())
    rows[0][1].write_bytes(b"changed")
    with pytest.raises(ValueError, match="Changed"):
        adapt.fit(model, rows, math.inf)


def test_training_loader_consults_only_pinned_train(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    Path("train").mkdir()
    path = Path("train/manifest.json")
    path.write_bytes(b"{}")
    monkeypatch.setattr(adapt, "TRAIN_MANIFEST", hashlib.sha256(path.read_bytes()).hexdigest())
    video = Path("train/synthetic.gray")
    video.write_bytes(bytes(5*88*88))

    def read(folder, limit):
        assert folder == Path("train") and limit is None
        return [(video, b"", "I")] * 555, adapt.TRAIN

    monkeypatch.setattr(adapt, "ev", SimpleNamespace(ft=adapt.ev.ft, read_inputs=read))
    assert len(adapt.train_rows({"<blank>": 0, "<unk>": 1, "▁I": 2, "▁": 3, "<eos>": 4})) == 555
    path.write_bytes(b"changed")
    with pytest.raises(ValueError, match="manifest"):
        adapt.train_rows({})


@pytest.mark.parametrize("errors,exact,win", [(435, 6, False), (412, 4, False), (434, 5, True)])
def test_only_matched_dev_win_opens_test(tmp_path, monkeypatch, errors, exact, win):
    monkeypatch.chdir(tmp_path)
    calls = []
    scores = {name: dict(clips=97, words=761, errors=e, exact=n)
              for name, e, n in (("matched", errors, exact), ("joint", 410, 8))}

    def evaluate(model, tokens, split):
        calls.append(split)
        if split == "test":
            assert json.loads((adapt.OUT / "decision.json").read_text())["winner"] == "usr_huge"
            assert (adapt.OUT / "encoder.pt").is_file()
        return scores

    monkeypatch.setattr(adapt, "fit", lambda *_: ({"encoder.linear_v.weight": torch.zeros(1)}, 1))
    monkeypatch.setattr(adapt, "evaluate", evaluate)
    adapt.trial(None, [], [None]*555, True, 540)
    assert calls == (["dev", "test"] if win else ["dev"])
    assert (adapt.OUT / "encoder.pt").exists() == win
    with pytest.raises(ValueError):
        adapt.qualifies({"matched": scores["matched"]})


def test_timeout_produces_no_packet_and_never_reads_an_evaluation_split(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)

    def timeout(*_):
        raise TimeoutError("simulated")

    monkeypatch.setattr(adapt, "fit", timeout)
    monkeypatch.setattr(adapt, "evaluate", lambda *_: pytest.fail("opened evaluation before finishing training"))
    adapt.trial(None, [], [None]*555, True, 1)
    decision = json.loads((adapt.OUT / "decision.json").read_text())
    assert decision["winner"] is None and decision["reason"] == "training_timeout"
    assert not (adapt.OUT / "encoder.pt").exists()
