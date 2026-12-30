"""No recorded videos, released weights or held answers needed."""
from hashlib import sha256
import json
import time
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import flare_adapt as study


def fixture():
    """One encoder layer with grouped keys and six tiny frozen decoder layers."""
    model = study.dual.Flare.__new__(study.dual.Flare)
    model.depth = 1
    model.w = w = {}
    generator = torch.Generator().manual_seed(73)

    def tensor(*shape):
        return torch.randn(shape, generator=generator) * .04

    def linear(name, output=64, inputs=64, bias=True):
        w[name+".weight"] = tensor(output, inputs)
        if bias:
            w[name+".bias"] = tensor(output)

    def norm(name, width=64):
        w[name+".weight"] = torch.ones(width)
        w[name+".bias"] = torch.zeros(width)

    norm("layer_norm", 192)
    linear("post_extract_proj", inputs=192)
    p = "encoder.layers.0."
    for name in ("input_layernorm1", "input_layernorm2", "input_layernorm3", "post_layernorm",
                 "conv.net.0", "conv.net.6"):
        w[p+name+".weight"] = torch.ones(64)
    for mlp in ("mlp1.", "mlp2."):
        for name in ("gate_proj", "up_proj", "down_proj"):
            linear(p+mlp+name, bias=False)
    for name in ("k_proj", "v_proj"):
        linear(p+"self_attn."+name)
    linear(p+"self_attn.q_proj", output=128)
    linear(p+"self_attn.o_proj", inputs=128, bias=False)
    linear(p+"conv.net.1", output=128)
    w[p+"conv.net.4.conv.weight"] = tensor(64, 1, 15)
    w[p+"conv.net.4.conv.bias"] = tensor(64)
    linear(p+"conv.net.8")
    norm("decoder.layer_norm")
    w["decoder.embed_tokens.weight"] = tensor(23, 64)
    for i in range(6):
        root = f"decoder.layers.{i}."
        for name in ("encoder_attn", "self_attn"):
            norm(root+name+"_layer_norm")
            for item in ("q", "k", "v", "out"):
                linear(root+name+"."+item+"_proj")
        norm(root+"final_layer_norm")
        linear(root+"fc1")
        linear(root+"fc2")
    return model


def test_batched_teacher_matches_original_padded_and_single_paths():
    model = fixture()
    x = torch.randn(8, 192)
    labels = torch.tensor([2, 10, 17, 2])
    study.parity(model, x, labels)
    valid = torch.arange(8)[None] < torch.tensor([8, 5])[:, None]
    padded = torch.stack((x, x.clone()))
    padded[1, 5:] = 123.
    memory = study.visual_memory(model, padded, valid)
    solo = study.visual_memory(model, x[None, :5], valid[1:, :5])
    torch.testing.assert_close(memory[1, :5], solo[0], atol=2e-5, rtol=2e-5)
    ids = torch.tensor([[2, 5, 6, 7], [2, 4, 1, 1]])
    full = study.teacher_logits(model, ids, memory, valid)
    prefix = study.teacher_logits(model, ids[1:, :2], solo, valid[1:, :5])
    torch.testing.assert_close(full[1, :2], prefix[0], atol=2e-5, rtol=2e-5)


def test_training_gradients_only_reach_visual_parameters():
    model = fixture()
    for name, w in model.w.items():
        w.requires_grad_(study.trainable(name))
    batch = [(torch.randn(n, 192), torch.tensor([2, 4, 7, 2])[:n]) for n in (6, 9)]
    loss = study.loss(model, batch)
    loss.backward()
    assert torch.isfinite(loss)
    for name, w in model.w.items():
        expected = name.startswith(("encoder.layers.", "post_extract_proj."))
        if expected:
            assert w.grad is not None and torch.isfinite(w.grad).all()
        if name.startswith(("decoder.", "layer_norm.")):
            assert not w.requires_grad and w.grad is None
    assert model.w[study.PROJECTION].grad.abs().sum() > 0


def test_projection_fit_is_rank_limited_and_preserves_base(monkeypatch):
    model = SimpleNamespace(w={study.PROJECTION: torch.zeros(24, 24), "decoder.fixed": torch.ones(2)})
    calls = []
    records = [(torch.eye(24), None, torch.tensor([i])) for i in range(24)]

    def objective(reader, batch, adapter):
        x, y = batch[0]
        calls.append(y.item())
        return (adapter(x) - x).square().mean()

    monkeypatch.setattr(study, "loss", objective)
    trained = study.fit(model, records, True, time.monotonic()+15)
    assert len(calls) == 96 and sorted(calls) == sorted(list(range(24))*4)
    assert torch.equal(model.w[study.PROJECTION], torch.zeros(24, 24))
    assert 0 < torch.linalg.matrix_rank(trained.w[study.PROJECTION]).item() <= 16
    assert model.w["decoder.fixed"] is trained.w["decoder.fixed"]
    with pytest.raises(ValueError, match="budget"):
        study.fit(model, records, True, 0)
    with pytest.raises(ValueError, match="Incomplete"):
        study.fit(model, records[:-1], True, time.monotonic()+15)


def test_all_300_once_per_pass_same_schedule_and_views():
    schedule = list(study.batches(300, False))
    assert len(schedule) == 200 and schedule == list(study.batches(300, False))
    for epoch in range(4):
        assert sorted(i for e, group in schedule if e == epoch for i, _ in group) == list(range(300))
    x = torch.arange(80.).reshape(40, 2)
    both = torch.cat((x, x), -1)
    before = both.clone()
    for seed in range(8):
        result = study.augment((both, both.flip(0), None), seed)
        assert torch.equal(result[:, :2], result[:, 2:])
    assert torch.equal(before, both)


def test_face_index_pins_exact_coverage_and_detects_mismatches():
    seen = [dict(id=f"train_{i:05}", frames=5, sha256=sha256(str(i).encode()).hexdigest()) for i in range(524)]
    faces = [dict(r, sha256=sha256(("face"+r["id"]).encode()).hexdigest()) for r in seen]
    faces[0] = dict(faces[0], frames=0, sha256=None)
    assert len(study.face_index(faces, seen[:24], complete=False)) == 524
    assert len(study.face_index(faces, seen, complete=True)) == 524
    for patch in (dict(frames=6), dict(sha256=seen[1]["sha256"]), dict(reference="oops"),
                  dict(sha256=faces[2]["sha256"]), dict(id=faces[2]["id"])):
        bad = [faces[0], faces[1] | patch, *faces[2:]]
        with pytest.raises(ValueError):
            study.face_index(bad, seen, complete=True)
    with pytest.raises(ValueError):
        study.face_index(faces, seen[:24], complete=True)


def test_no_reference_crosses_decoding_boundary_and_arms_resume(tmp_path, monkeypatch):
    raw = bytes(7744*5)
    clip = tmp_path/"clip.gray"
    clip.write_bytes(raw)
    row = dict(role="check", path=str(clip), frames=5, sha256=sha256(raw).hexdigest())
    held = [row] + [dict(role="check", path=None)]*199
    calls = []

    def decode(data, *, face, beam):
        calls.append((data, face, beam))
        return ["candidate"]

    fake = SimpleNamespace(hypotheses=decode)
    recipe = study.protocol("lips", None, "support24")
    result = study.predict_arm(fake, held, {}, recipe)
    assert calls == [(raw, None, 6)]
    assert result["predictions"] == [["candidate"]] + [[""]]*199
    target = tmp_path / "result.json"
    study.write(target, result)
    assert study.load_result(target, held, recipe) == result["predictions"]
    with pytest.raises(ValueError):
        study.load_result(target, held, study.protocol("lips", None, "frozen"))
    result["predictions"][0] = ["edited"]
    target.write_text(json.dumps(result))
    with pytest.raises(ValueError):
        study.load_result(target, held, recipe)
    with pytest.raises(ValueError, match="blinded"):
        study.predict_arm(fake, [row | dict(reference="not allowed")] + held[1:], {}, recipe)
    with pytest.raises(ValueError, match="training"):
        study.cache(fake, held, {}, None, False)


def test_label_filter_and_protocol():
    texts = []
    sp = SimpleNamespace(encode=lambda text, out_type: texts.append(text) or [4, 5])
    assert study.target(sp, "It's a test, really!") == [4, 5]
    assert texts == ["it's a test really"]
    with pytest.raises(ValueError):
        study.target(SimpleNamespace(encode=lambda *a, **kw: [3]), "word")
    assert study.protocol("lips", None, "support24")["large"] is None
    assert study.protocol("both", "2"*64, "conversation324")["small"]["steps"] == 96
    for bad in (("lips", "2"*64), ("both", None)):
        with pytest.raises(ValueError):
            study.protocol(*bad, "frozen")


def test_bfloat16_teacher_and_gradients_are_finite():
    model = fixture()
    model.w[study.PROJECTION].requires_grad_(True)
    records = [(torch.randn(n, 192), torch.tensor([2, 4, 8, 2])) for n in (7, 10)]
    with torch.autocast("cpu", dtype=torch.bfloat16):
        value = study.loss(model, records)
    value.backward()
    assert torch.isfinite(value)
    assert torch.isfinite(model.w[study.PROJECTION].grad).all()


def test_large_fit_uses_all_training_clips_and_keeps_the_parent_immutable(monkeypatch):
    # Tiny scalar stand-ins exercise the full optimizer schedule, no VSR checkpoint.
    weights = {f"encoder.layers.{i}.test{j}.weight": torch.ones(1) for i in range(18) for j in range(25)}
    weights[study.PROJECTION] = torch.zeros(2, 2)
    weights["decoder.fixed"] = torch.ones(3)
    original = SimpleNamespace(depth=18, w=weights)
    records = [(torch.ones(8, 2), torch.zeros(8, 2), i) for i in range(300)]
    seen = []

    def objective(model, batch, adapter):
        assert adapter is None
        seen.extend(y for x, y in batch)
        return (model.w[study.PROJECTION] - 1).square().mean() + model.w["encoder.layers.0.test0.weight"].sum()

    monkeypatch.setattr(study, "loss", objective)
    trial = study.fit(original, records, False, time.monotonic()+15)
    assert len(seen) == 1200 and sorted(seen) == sorted(list(range(300))*4)
    assert not torch.equal(trial.w[study.PROJECTION], weights[study.PROJECTION])
    assert torch.equal(weights[study.PROJECTION], torch.zeros(2, 2))
    assert weights["encoder.layers.0.test0.weight"].item() == 1
    assert trial.w["encoder.layers.0.test0.weight"].item() < 1
    assert trial.w["decoder.fixed"] is weights["decoder.fixed"]
    assert not any(w.requires_grad for w in trial.w.values())


def test_local_score_verifies_all_predictions_before_opening_answers(tmp_path, monkeypatch):
    session = study.session
    held = [dict(role="check", session=i//50+17, path="synthetic") for i in range(200)]
    choices = [["synthetic"] for _ in held]
    original = tmp_path / "original"
    fit = tmp_path / "fit"
    predictions = tmp_path / "previous.json"
    old = dict(protocol=session.protocol(study.control.INDEX), predictions={k: choices for k in session.KEYS})
    fit.write_text(json.dumps(dict(packets=dict(control="3"*64, treatment="4"*64))))
    predictions.write_text(json.dumps(dict(protocol=study.control.protocol(fit),
                                           predictions={k: choices for k in study.control.KEYS})))
    monkeypatch.setattr(session, "read", lambda path, sha: old if path == original else [])
    monkeypatch.setattr(session, "split", lambda data: ([], held))
    opened = []

    def references(path, rows):
        opened.append(path)
        return ["synthetic"]*len(rows), list(range(0, 200, 5))

    monkeypatch.setattr(session, "reference_sets", references)
    args = SimpleNamespace(reserve=tmp_path, results=tmp_path, original=original,
                           quick=False, conversation=predictions, fit=fit, faces_sha256="b"*64)
    for view in ("lips", "both"):
        where = tmp_path / ("flare-"+view)
        where.mkdir()
        for arm in study.FULL:
            recipe = study.protocol(view, args.faces_sha256 if view == "both" else None, arm)
            packet = dict(protocol=recipe, predictions=choices, seconds=1., face_fallbacks=0,
                          prediction_sha256=sha256(session.encode(choices)).hexdigest())
            target = where / (arm+".json")
            if view == "both" and arm == study.FULL[-1]:
                with pytest.raises(ValueError, match="Missing"):
                    study.score(args)
                assert opened == []
            target.write_text(json.dumps(packet))
    # Exercise real paired reporting with a tiny resampling budget.
    compare = study.paired.compare
    monkeypatch.setattr(study.paired, "compare", lambda *a: compare(*a, draws=32))
    result = study.score(args)
    assert opened == [tmp_path]
    assert result["all"]["scores"]["lips_conversation324"]["exact"] == 200
    assert result["short"]["comparisons"]["both_support24_vs_lips_support24"]["tied"] == 40
    assert result["short"]["comparisons"]["lips_conversation324_vs_auto324"]["tied"] == 40
