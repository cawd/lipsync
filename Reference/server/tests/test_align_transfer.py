import json
from pathlib import Path
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import align_transfer as study


def test_monotone_path_tracks_nonuniform_repetitions_and_breaks_ties():
    # Extra silent frames at A and extra voiced frames at C.
    x, y = torch.tensor([0, 0, 1, 2, 3]), torch.tensor([0, 1, 2, 2, 3])
    cost = (x[:, None] != y[None, :]).float()
    path, score = study.dtw(cost)
    assert path == [(0, 0), (1, 0), (2, 1), (3, 2), (3, 3), (4, 4)]
    assert score == pytest.approx(2 * study.GAP / len(path))
    assert study.dtw(torch.zeros(4, 4)) == ([(i, i) for i in range(4)], 0.)
    for n, m in [(1, 5), (5, 1), (31, 8), (8, 31), (13, 17)]:
        path, score = study.dtw(torch.zeros(n, m))
        assert (path[0], path[-1]) == ((0, 0), (n-1, m-1))
        assert score == pytest.approx(abs(n-m) * study.GAP / max(m, n))
        assert all((a-i, b-j) in {(1, 1), (0, 1), (1, 0)}
                   for (i, j), (a, b) in zip(path, path[1:]))


def test_targets_match_path_means_remove_static_offsets_and_detach_teacher():
    silent = torch.tensor([[1., 0.], [0., 1.], [-1., 0.]], requires_grad=True)
    voiced = torch.tensor([[1., 0.], [.2, 1.], [-.2, 1.], [-1., 0.]], requires_grad=True)
    target, cost = study.align(silent, voiced)
    units = study.articulation(voiced)
    torch.testing.assert_close(target, torch.stack([units[0], units[1:3].mean(0), units[3]]))
    shifted, shifted_cost = study.align(silent + 17, voiced * 2 + 3)
    torch.testing.assert_close(shifted, target)
    assert cost == pytest.approx(shifted_cost, abs=1e-6)
    assert target.shape == silent.shape and not target.requires_grad
    assert study.align(silent, silent)[1] == pytest.approx(0., abs=1e-6)


def test_transfer_averages_per_clip_ignores_padding_and_unmatched_examples():
    student = torch.tensor([[[1., 0.], [-1., 0.], [float("nan"), 0.]],
                            [[0., 1.], [0., 0.], [0., -1.]]], requires_grad=True)
    target = torch.tensor([[0., 1.], [0., -1.]], requires_grad=True)
    loss = study.state_loss(student, [2, 3], [target, None])
    assert float(loss.detach()) == pytest.approx(.5)
    loss.backward()
    assert student.grad.isfinite().all() and target.grad is None
    assert student.grad[0, 0, 1] < 0 and student.grad[0, 1, 1] > 0
    assert not student.grad[0, 2:].any() and not student.grad[1].any()
    student.grad = None
    zero = study.state_loss(student, [2, 3], [None, None])
    zero.backward()
    assert zero.item() == 0 and not student.grad.any()
    for lengths, targets in [([3, 3], [target, None]), ([0, 3], [None, None]), ([2, 3], [target])]:
        with pytest.raises(ValueError):
            study.state_loss(student, lengths, targets)


def test_static_and_nonfinite_states_and_training_only_cutoff():
    x = torch.ones(4, 3, dtype=torch.bfloat16, requires_grad=True)
    target, score = study.align(x, x)
    assert score == 1 and target.dtype == torch.float32 and not target.any()
    loss = study.state_loss(x[None], [4], [target])
    loss.backward()
    assert loss.dtype == torch.float32 and x.grad.isfinite().all()
    for cost in (torch.empty(1, 0), torch.zeros(376, 1), torch.ones(2),
                 torch.tensor([[float("inf")]]), torch.tensor([[-.1]])):
        with pytest.raises(ValueError):
            study.dtw(cost)
    with pytest.raises(ValueError):
        study.align(x, x * float("nan"))
    with pytest.raises(ValueError):
        study.align(x, x[:, :1])
    pairs = {f"{i:03}": (i, i // 7) for i in reversed(range(554))}
    assert list(study.retain(pairs).values()) == list(range(416))
    with pytest.raises(ValueError):
        study.retain({"x": (x, float("nan"))})


def test_training_sources_are_pinned_and_never_request_evaluation(monkeypatch, tmp_path):
    monkeypatch.chdir(tmp_path)
    for folder in ("train", "pairs"):
        path = Path(folder) / "manifest.json"
        path.parent.mkdir()
        path.write_text("[]")
        monkeypatch.setitem(study.MANIFESTS, folder, study.paired.digest(path))
    labels = torch.tensor([1, 2])
    silent = [(5, Path(f"train/{i}.gray"), f"s{i}", labels) for i in range(555)]
    voiced = [(6, Path(f"pairs/{i}.gray"), f"v{i}", labels) for i in range(554)]
    data = {"train": (silent, study.paired.TRAIN), "pairs": (voiced, study.PAIRS)}
    monkeypatch.setattr(study.ft, "dataset", lambda options, _: data[options.data.name])
    assert study.training_rows(None) == (silent, voiced)
    for row in [(5, Path("x.gray"), "v0", labels), (5, Path("0.gray"), "s90", labels),
                (5, Path("0.gray"), "v0", labels.flip(0))]:
        data["pairs"] = ([row, *voiced[1:]], study.PAIRS)
        with pytest.raises(ValueError, match="Unmatched"):
            study.training_rows(None)
    data["pairs"] = (voiced, study.paired.SPLIT)
    with pytest.raises(ValueError, match="population"):
        study.training_rows(None)
    data["pairs"] = (voiced, study.PAIRS)
    Path("pairs/manifest.json").write_text("[1]")
    with pytest.raises(ValueError, match="manifest"):
        study.training_rows(None)


def test_cache_joins_by_id_not_duration_or_matching_label(monkeypatch):
    a, b, c = (f"TaL80_01fi_00{i}_sil" for i in range(3))
    y = torch.tensor([1])

    def row(key, n):
        return n, Path(key + ".gray"), None, y

    silent = [row(a, 5), row(c, 6), row(b, 7)]
    voiced = [row(b, 5), row(a, 8)]
    monkeypatch.setattr(study, "training_rows", lambda _: (silent, voiced))
    block = SimpleNamespace(norm_final=torch.nn.Identity())
    video = SimpleNamespace(encoder=SimpleNamespace(encoders=[block] * 6),
                            proj_encoder=torch.nn.Linear(2, 2))

    def features(_, chunk, device, mirror=False, shift=False):
        assert mirror == shift
        values = [torch.ones(r[0], 2) * (-1 if mirror else 1) for r in chunk]
        return torch.nn.utils.rnn.pad_sequence(values, batch_first=True, padding_value=float("nan"))

    monkeypatch.setattr(study.ft, "frontend", features)
    monkeypatch.setattr(study.ft, "encode", lambda _, x, mask: block.norm_final(x))
    matched = []

    def align(x, z):
        assert not torch.is_grad_enabled()
        assert x.isfinite().all() and z.isfinite().all()
        matched.append((len(x), len(z)))
        return x, .4

    monkeypatch.setattr(study, "align", align)
    groups, targets, stats = study.cache(SimpleNamespace(video=video))
    assert matched == [(5, 8), (7, 5)]
    assert set(targets) == {a, b} and stats["unmatched"] == 1
    assert [k for k, _ in groups[0]] == [a, c, b]
    for _, (x, label, mirror) in groups[0]:
        assert torch.equal(label, y) and torch.equal(x, -mirror)


def test_tiny_real_conformer_trains_only_adapter_and_matches_views(monkeypatch):
    # No checkpoint or recordings. Exercise the actual nested ESPnet block,
    # joint CTC/attention objective, adapter hook, gradient scaling and fold.
    pytest.importorskip("sentencepiece")
    if not (Path(__file__).resolve().parents[1] / "vendor/auto_avsr/espnet").is_dir():
        pytest.skip("Auto-AVSR source is optional")
    import avsr  # registers the vendored ESPnet path
    from espnet.nets.pytorch_backend.encoder.conformer_encoder import ConformerEncoder
    from espnet.nets.pytorch_backend.decoder.transformer_decoder import TransformerDecoder

    torch.manual_seed(7)
    net = torch.nn.Module()
    net.proj_encoder = torch.nn.Linear(4, 8)
    net.encoder = ConformerEncoder(attention_dim=8, attention_heads=2, linear_units=12,
                                  num_blocks=7, cnn_module_kernel=3)
    net.decoder = TransformerDecoder(odim=6, attention_dim=8, attention_heads=2,
                                     linear_units=12, num_blocks=1)
    net.ctc = torch.nn.Module()
    net.ctc.ctc_lo = torch.nn.Linear(8, 6)
    net.criterion = SimpleNamespace(smoothing=.1)
    net.sos = net.eos = 5
    net.ignore_id, net.blank, net.odim, net.ctc_weight = -1, 0, 6, .1
    net.eval().requires_grad_(False)
    before = {k: v.clone() for k, v in net.state_dict().items()}
    x, y = torch.randn(6, 4), torch.tensor([1, 2])
    groups = [[("a", (x, y, -x)), ("b", (x[:5], y, -x[:5]))]]
    targets = {"a": study.articulation(torch.randn(6, 8))}
    seen = []
    original = study.ft.augmented_record

    def observe(row, rng):
        features, label = original(row, rng)
        seen.append(features)
        return features, label

    monkeypatch.setattr(study.ft, "augmented_record", observe)
    control, w0 = study.fit_arm(net, groups, targets, "control")
    trial, w1 = study.fit_arm(net, groups, targets, "aligned")
    assert w0 == 0 < w1 <= 100 and control.isfinite().all() and trial.isfinite().all()
    assert not torch.equal(control, trial) and not torch.equal(control, net.proj_encoder.weight)
    n = study.EPOCHS * 2
    assert len(seen) == 2 * n and all(torch.equal(a, b) for a, b in zip(seen[:n], seen[n:]))
    assert all(torch.equal(v, before[k]) for k, v in net.state_dict().items())
    assert all(p.grad is None for p in net.parameters())
    with pytest.raises(ValueError, match="calibration"):
        study.fit_arm(net, groups, {}, "aligned")
    assert not net.proj_encoder._forward_hooks and not net.encoder.encoders[study.BLOCK].norm_final._forward_hooks


def test_projection_packets_reject_bad_weights_wrong_arms_and_changes(tmp_path, monkeypatch):
    monkeypatch.setattr(study, "OUT", tmp_path)
    net = torch.nn.Module()
    net.proj_encoder = torch.nn.Linear(4, 3)
    projection = torch.randn(3, 4)
    report = dict(recipe=study.RECIPE, coverage={"matched": 554}, packets={}, state_weight=.5)
    path = tmp_path / "aligned.pt"
    packet = dict(recipe=study.RECIPE, coverage=report["coverage"], state_weight=.5, arm="aligned")
    for weights in ({study.PROJECTION: torch.ones(2, 4)}, {study.PROJECTION: projection * float("inf")},
                    {study.PROJECTION: projection, "decoder.weight": projection},
                    {study.PROJECTION: projection.half()}):
        torch.save(dict(packet, weights=weights), path)
        report["packets"]["aligned"] = study.paired.digest(path)
        with pytest.raises(ValueError):
            study.restore(net, "aligned", report)
    torch.save(dict(packet, weights={study.PROJECTION: projection}), path)
    report["packets"]["aligned"] = study.paired.digest(path)
    study.restore(net, "aligned", report)
    torch.testing.assert_close(net.proj_encoder.weight, projection)
    with pytest.raises(ValueError):
        study.restore(net, "prior", report)
    path.write_bytes(b"changed")
    with pytest.raises(ValueError, match="Changed"):
        study.restore(net, "aligned", report)


def test_gate_requires_strict_gain_and_seals_selection(monkeypatch, tmp_path):
    monkeypatch.setattr(study, "OUT", tmp_path)
    scores = {k: dict(words=761, clips=97, exact=5, errors=435) for k in ("prior", *study.ARMS)}
    assert study.select(scores) is None
    scores["aligned"].update(errors=430, exact=4)
    assert study.select(scores) is None
    scores["aligned"]["exact"] = 5
    scores["control"]["errors"] = 430
    assert study.select(scores) is None
    scores["control"]["errors"] = 431
    assert study.select(scores) == "aligned"
    path = tmp_path / "selected.pt"
    path.write_bytes(b"synthetic")
    decision = dict(recipe=study.RECIPE, dev=study.paired.SPLIT, winner="aligned", beam=6,
                    sha256=study.paired.digest(path), scores=scores)
    study.write("decision.json", decision)
    with pytest.raises(FileExistsError):
        study.write("decision.json", {})
    path.write_bytes(b"changed")
    with pytest.raises(ValueError, match="frozen"):
        study.check_winner()
    scores["control"]["clips"] = 96
    with pytest.raises(ValueError, match="Incomplete"):
        study.select(scores)
    scores["control"]["clips"] = 97
    scores["prior"]["errors"] = 436
    with pytest.raises(ValueError, match="Baseline"):
        study.select(scores)
    del scores["control"]
    with pytest.raises(ValueError, match="Incomplete"):
        study.select(scores)


def test_blinded_scoring_and_full_selected_packet(monkeypatch, tmp_path):
    monkeypatch.chdir(tmp_path)
    study.OUT.mkdir()
    net = torch.nn.Module()
    net.proj_encoder = torch.nn.Linear(1, 1)
    net.proj_encoder.weight.detach().zero_()
    net.encoder = torch.nn.Module()
    net.encoder.encoders = torch.nn.ModuleList([torch.nn.Linear(1, 1) for _ in range(12)])
    net.encoder.after_norm = torch.nn.LayerNorm(1)
    net.decoder = torch.nn.Linear(1, 1)
    net.ctc = torch.nn.Linear(1, 1)
    net.frontend = torch.nn.Linear(1, 1)
    net.eval().requires_grad_(False)
    prior = {k: p.detach().clone() for k, p in net.named_parameters() if k.startswith(("proj_encoder.", "encoder."))}
    torch.save(dict(weights=prior), "prior.pt")
    report = dict(recipe=study.RECIPE, coverage={"matched": 554}, packets={}, state_weight=1.)
    for i, arm in enumerate(study.ARMS, 1):
        study.write(arm + ".pt", dict(recipe=study.RECIPE, arm=arm, state_weight=i-1,
                    coverage=report["coverage"], weights={study.PROJECTION: torch.tensor([[float(i)]])}))
        report["packets"][arm] = study.paired.digest(study.OUT / (arm + ".pt"))
    study.write("fit.json", report)

    folder = Path("dev")
    folder.mkdir()
    rows = [dict(id=f"TaL80_{i%12:02}fi_{i:03}_sil", reference="go " * (8 if i < 82 else 7))
            for i in range(97)]
    for row in rows:
        (folder / (row["id"] + ".gray")).touch()
    (folder / "manifest.json").write_text(json.dumps(rows))
    monkeypatch.setitem(study.MANIFESTS, "dev", study.paired.digest(folder / "manifest.json"))
    refs = [r["reference"] for r in rows]
    cache = [([(torch.tensor([i]), torch.tensor([1])) for i in range(97)], refs)]
    monkeypatch.setattr(study.beam.ev, "cache_data", lambda *_: (cache, study.paired.SPLIT))

    def blinded(model, inputs, width):
        assert width == 6 and all(not labels for _, labels in inputs)
        assert all(y is None for batch, _ in inputs for _, y in batch)
        # Five exact. The other 92 clips miss four or five words apiece.
        extra = 67 - int(model.video.proj_encoder.weight.item())
        return [[ref if i < 5 else "go " * (len(ref.split()) - 4 - (i < 5 + extra))]
                for i, ref in enumerate(refs)]

    monkeypatch.setattr(study.beam, "predict", blinded)
    study.evaluate(SimpleNamespace(video=net), "dev")
    result = study.read_report("decision.json")
    assert result["winner"] == "aligned" and result["scores"]["aligned"]["errors"] == 433
    assert result["comparisons"]["aligned_vs_control"]["delta_errors"] == -1
    assert "go " not in json.dumps(result)
    payload = torch.load(study.check_winner(), weights_only=True, map_location="cpu")
    assert payload["base_sha256"] == study.paired.BASE and payload["initial_sha256"] == study.paired.PUBLIC_PRIOR
    assert payload["weights"][study.PROJECTION].item() == 2
    assert set(payload["weights"]) == set(prior)
    assert all(torch.equal(v, payload["weights"][k]) for k, v in prior.items() if k != study.PROJECTION)
    assert len(json.loads((study.OUT / "aligned.pred").read_bytes())) == 97
    # Even a matching receipt for a projection-only export is insufficient.
    payload["weights"] = {study.PROJECTION: payload["weights"][study.PROJECTION]}
    torch.save(payload, study.OUT / "selected.pt")
    result["sha256"] = study.paired.digest(study.OUT / "selected.pt")
    (study.OUT / "decision.json").write_text(json.dumps(result))
    with pytest.raises(ValueError, match="Incomplete"):
        study.check_winner()
