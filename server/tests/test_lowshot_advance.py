"""Small CPU fixtures. No external data, saved models, or reserve labels."""
from hashlib import sha256
import json
from pathlib import Path
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import lowshot_advance as study

nn = torch.nn


def test_affine_is_identity_then_folds_into_batchnorm_and_stays_bounded():
    net = nn.Sequential(nn.BatchNorm3d(3), nn.SiLU()).eval().requires_grad_(False)
    net[0].running_mean[:] = torch.tensor([1., 0., -2.])
    net[0].running_var[:] = torch.tensor([2., 1., .5])
    net[0].weight[:] = torch.tensor([-3., 0., 2.])
    net[0].bias[:] = torch.tensor([.3, .2, -.1])
    original = {k: p.clone() for k, p in net.state_dict().items()}
    x = torch.randn(1, 3, 4, 2, 2)
    params = study.VisualAffine(net)
    first = torch.func.functional_call(net, params.folded(net), (x,))
    assert torch.equal(first, net(x))
    first.sum().backward()
    assert torch.count_nonzero(params.deltas[0].grad) == 4  # dead channel stays disabled
    with torch.no_grad():
        params.deltas[0][0].fill_(50.)
        params.deltas[0][1].fill_(-50.)
    folded = params.folded(net)
    scaled = torch.func.functional_call(net, folded, (x,))
    layer = net[0]
    z = (x - layer.running_mean.view(1, 3, 1, 1, 1)) / (layer.running_var.view(1, 3, 1, 1, 1) + layer.eps).sqrt()
    expected = ((1 + study.LIMIT) * z - study.LIMIT) * layer.weight.view(1, 3, 1, 1, 1)
    torch.testing.assert_close(scaled, net[1](expected + layer.bias.view(1, 3, 1, 1, 1)))
    assert all(torch.equal(p, original[k]) for k, p in net.state_dict().items())
    with pytest.raises(ValueError, match="Freeze"):
        study.VisualAffine(net.train())


class ToyAdapter(nn.Module):
    def __init__(self, layer, rank):
        super().__init__()
        self.down = nn.Linear(layer.in_features, rank, bias=False)
        self.up = nn.Linear(rank, layer.out_features, bias=False)
        nn.init.zeros_(self.up.weight)

    def forward(self, x):
        return self.up(self.down(x))


def test_fit_matched_schedule_frozen_base_and_no_leak_on_failure(monkeypatch):
    video = nn.Module()
    video.frontend = nn.Sequential(nn.BatchNorm2d(2), nn.Flatten(start_dim=2))
    video.proj_encoder = nn.Linear(4, 1)
    video.requires_grad_(False).eval()
    frozen = {k: p.clone() for k, p in video.state_dict().items()}
    original = study.protocol()
    monkeypatch.setattr(study, "protocol", lambda: dict(original, clips=3, passes=2, updates_per_fit=6,
                                                        affine_parameters=4))
    values = torch.arange(1., 4.).view(3, 1, 1, 1).expand(3, 2, 2, 2)
    pairs = [(values, i, 1+i%2, i) for i in range(3)]
    history = []

    def objective(reader, batch):
        x, label = batch[0]
        assert len(x) == 1 + label % 2
        history.append(label)
        return (reader.proj_encoder(x) - label).square().mean()

    monkeypatch.setattr(study.ft, "joint_loss", objective)
    adapted, changes = study.fit(video, pairs, study.VisualAffine(video.frontend), ToyAdapter)
    assert set(changes) == {"0.weight", "0.bias"}
    assert history == [1, 0, 2, 2, 0, 1]  # same seed, in-place shuffle over each pass
    assert not torch.equal(adapted, video.proj_encoder.weight)
    assert not video.proj_encoder._forward_hooks
    assert all(torch.equal(p, frozen[k]) for k, p in video.state_dict().items())

    def fail(*_):
        raise RuntimeError("abort")

    monkeypatch.setattr(study.ft, "joint_loss", fail)
    with pytest.raises(RuntimeError, match="abort"):
        study.fit(video, pairs, study.VisualAffine(video.frontend), ToyAdapter)
    assert not video.proj_encoder._forward_hooks
    assert all(torch.equal(p, frozen[k]) for k, p in video.state_dict().items())


def test_real_cache_capture_preserves_ties_padding_and_optimizer_order(tmp_path, monkeypatch):
    class Tiny(nn.Module):
        def __init__(self):
            super().__init__()
            self.net = nn.Sequential(nn.Conv3d(1, 2, (3, 1, 1), padding=(1, 0, 0)), nn.BatchNorm3d(2))

        def forward(self, x):
            return self.net(x.transpose(1, 2)).mean((-1, -2)).transpose(1, 2)

    video = nn.Module()
    video.frontend = Tiny()
    video.proj_encoder = nn.Linear(2, 1)
    video.requires_grad_(False).eval()
    model = SimpleNamespace(video=video, labels=lambda text: torch.tensor([int(text)]))
    rows = []
    for i in range(24):
        # Deliberately repeat lengths across group boundaries.
        n = 5 + (i * 3) % 5
        path = tmp_path / f"sample{i}.gray"
        data = bytes([10*i + 1]) * (n * 7744)
        path.write_bytes(data)
        rows.append(dict(path=str(path), frames=n, reference=str(i), id=f"train_{i:05}", role="fit",
                         sha256=sha256(data).hexdigest()))
    monkeypatch.setattr(study.session, "SUPPORT", sha256(study.session.encode(rows)).hexdigest())
    # Exercise the real few.features and finetune.frontend, changing only device.
    original = study.few.beam.ev.ft.frontend
    monkeypatch.setattr(study.few.beam.ev.ft, "frontend", lambda net, batch, _: original(net, batch, "cpu"))
    cached = study.few.features(model, rows)
    clips, pairs = study.read_support(model, rows)
    assert len({id(group) for group, *_ in pairs}) == 4
    assert not video.frontend._forward_pre_hooks
    for i, (pixels, j, n, labels) in enumerate(pairs):
        assert labels.item() == i and n == rows[i]["frames"]
        assert pixels.shape[0] == 6 and not pixels[j, n:].count_nonzero()
        assert torch.equal(clips[rows[i]["path"]], cached[rows[i]["path"]])
    study.check_replay(video.frontend, study.VisualAffine(video.frontend), rows, clips, pairs)
    a, b = next((a, b) for a in range(24) for b in range(a) if rows[a]["frames"] == rows[b]["frames"])
    pairs[a], pairs[b] = pairs[b], pairs[a]
    with pytest.raises(ValueError, match="Initial affine"):
        study.check_replay(video.frontend, study.VisualAffine(video.frontend), rows, clips, pairs)

    calls = []
    def learn(reader, data, samples):
        calls.append("original")
        assert samples == rows and all(torch.equal(data[k], cached[k]) for k in data)
        return reader.video.proj_encoder.weight.clone()

    def fit(reader, records, visual, adapter):
        calls.append("affine")
        assert [r[-1].item() for r in records] == list(range(24))
        return reader.proj_encoder.weight.clone(), visual.folded(reader.frontend)

    monkeypatch.setattr(study.few, "learn", learn)
    monkeypatch.setattr(study, "fit", fit)
    study.fit_both(model, rows, ToyAdapter)
    assert calls == ["original", "affine"]
    Path(rows[0]["path"]).write_bytes(b"changed")
    with pytest.raises(ValueError, match="Clip changed"):
        study.read_support(model, rows)
    assert not video.frontend._forward_pre_hooks


def test_versioned_protocol_separates_original_from_grouped_study():
    v1 = study.protocol(True, version=1)
    v2 = study.protocol(True)
    assert v2 == dict(v1, version=2, frontend_batch=6, control="fewshot_study.learn")
    with pytest.raises(ValueError, match="Unknown protocol"):
        study.protocol(version=99)


def test_decoder_rebuilds_features_per_arm_and_restores_on_error(monkeypatch):
    layer = nn.BatchNorm2d(2).eval().requires_grad_(False)
    model = SimpleNamespace(video=SimpleNamespace(frontend=layer))
    queries = [dict(id=str(i), path=str(i), frames=210-i, role="check", user="1") for i in range(200)]
    projection = torch.eye(2)
    changes = {"weight": torch.tensor([1.1, .9])}
    visited = []

    def features(reader, active):
        visited.append(layer.weight.tolist())
        assert active[0]["id"] == "199"
        return {}

    def predict(reader, clips, active, updates, width):
        assert width == 6 and updates["1"] is projection
        return [[r["id"]] for r in active]

    monkeypatch.setattr(study.few, "features", features)
    monkeypatch.setattr(study.few, "predict", predict)
    outputs = [study.decode(model, queries, projection, overrides) for overrides in ({}, changes)]
    assert outputs[0] == outputs[1] == [[str(i)] for i in range(200)]
    assert visited == [[1., 1.], changes["weight"].tolist()]
    assert layer.weight.tolist() == [1., 1.]
    monkeypatch.setattr(study.few, "features", lambda *_: (_ for _ in ()).throw(RuntimeError("abort")))
    with pytest.raises(RuntimeError, match="abort"):
        study.decode(model, queries, projection, changes)
    assert layer.weight.tolist() == [1., 1.]
    queries[-1]["reference"] = "invalid"
    with pytest.raises(ValueError, match="blinded"):
        study.decode(model, queries, projection, changes)
    with pytest.raises(ValueError, match="support"):
        study.read_support(None, queries[:24])


def test_extra_preparation_never_reads_manifest_or_copies_unused_clips(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    source = Path("continued")
    source.mkdir()
    root = Path("continued-blind")
    (source / "SOURCE.txt").write_bytes(b"synthetic")
    monkeypatch.setattr(study, "NOTICE", sha256(b"synthetic").hexdigest())
    notes = [{"id": "unused"}] * 324
    for i in range(300):
        key = f"train_{(i%26)*50+i//26:05d}"
        blob = i.to_bytes(2) * (7744*5//2)
        (source / (key + ".gray")).write_bytes(blob)
        notes.append(dict(id=key, frames=5, sha256=sha256(blob).hexdigest()))
    notes += [{"id": "unused"}] * 5
    inventory = study.session.encode([{"rows": notes}])
    monkeypatch.setattr(study, "INVENTORY", sha256(inventory).hexdigest())
    (source / "inventory.json").write_bytes(inventory)
    study.prepare_extra(source, root)
    assert len(list(root.iterdir())) == 302
    rows = study.blind_extra([])
    assert len(rows) == 300 and not any("reference" in r for r in rows)
    with pytest.raises(ValueError, match="overlap"):
        study.blind_extra(rows[:1])
    (root / "manifest.json").write_bytes(b"[]")
    with pytest.raises(ValueError, match="unblinded"):
        study.blind_extra([])

    labels = [{"id": r["id"], "reference": "five words in this example"} for r in rows]
    manifest = json.dumps(labels).encode()
    (source / "manifest.json").write_bytes(manifest)
    monkeypatch.setattr(study, "MANIFEST", sha256(manifest).hexdigest())
    preds = dict(projection=[["five words in this example"]] * 300, affine=[["wrong"]] * 300)
    summary = study.extra_score(source, preds)
    assert summary["all"]["scores"]["projection"]["exact"] == 300
    assert summary["short"]["comparisons"]["affine_vs_projection"]["sessions_hurt"] == 26
    assert b"five words" not in study.session.encode(summary)
