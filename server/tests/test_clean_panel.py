"""Synthetic tensors and invented sentences only. No inference or real checkpoints."""
from hashlib import sha256
import json
import sys
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import clean_panel as panel

nn = torch.nn
CHECKPOINT, DATASET = "a" * 64, "d" * 64


def video():
    model = nn.Module()
    model.proj_encoder = nn.Linear(2, 2)
    model.encoder = nn.Module()
    model.encoder.after_norm = nn.LayerNorm(2)
    model.encoder.encoders = nn.ModuleList()
    for _ in range(12):
        block = nn.Module()
        block.self_attn = nn.Module()
        block.self_attn.linear_q = nn.Linear(2, 2)
        block.self_attn.linear_v = nn.Linear(2, 2)
        model.encoder.encoders.append(block)
    model.decoder = nn.Linear(2, 2)
    return model.eval().requires_grad_(False)


def packet(model):
    spec = panel.prior_spec(CHECKPOINT, DATASET)
    metadata = {k:v for k,v in spec.items() if k not in ("checkpoint_sha256", "plan_sha256")}
    return dict(**metadata, loss=1.25, weights={k: torch.ones_like(v) for k,v in model.named_parameters()
                                               if k.startswith(panel.TRAINABLE)})


def test_weighted_and_equal_sources_are_distinct_recipes():
    data = packet(video())
    regular = panel.prior_spec(CHECKPOINT, DATASET)
    weighted = panel.prior_spec(CHECKPOINT, DATASET, balanced=True)
    assert weighted == dict(regular, balance_sources=True)
    with pytest.raises(ValueError, match="recipe"):
        panel.validate_packet(data, weighted)
    data.update(balance_sources=True)
    assert panel.validate_packet(data, weighted) is data["weights"]
    with pytest.raises(ValueError, match="recipe"):
        panel.validate_packet(data, regular)


def test_clean_loader_verifies_file_then_installs_only_complete_visual_update(tmp_path, monkeypatch):
    reader = SimpleNamespace(video=video())
    path = tmp_path / "epoch-004.pt"
    torch.save(packet(reader.video), path)
    fingerprint = sha256(path.read_bytes()).hexdigest()
    original = reader.video.decoder.weight.clone()
    calls = []
    monkeypatch.setattr(panel.day, "stock", lambda: calls.append(True) or reader)
    with pytest.raises(ValueError, match="checkpoint digest"):
        panel.load_clean(CHECKPOINT, DATASET, path)
    with pytest.raises(ValueError, match="cohort"):
        panel.load_clean(fingerprint, "c"*64, path)
    assert not calls
    assert panel.load_clean(fingerprint, DATASET, path) is reader
    assert calls == [True]
    assert torch.equal(reader.video.decoder.weight, original)
    assert all(torch.all(p == 1) for k,p in reader.video.named_parameters() if k.startswith(panel.TRAINABLE))
    assert not any(p.requires_grad for p in reader.video.parameters())


@pytest.mark.parametrize("bad", [dict(initial_sha256="a"*64), dict(complete=False), dict(epoch=3),
                                 dict(processed=1555), dict(auxiliary_clips=5000), dict(teacher="paired"),
                                 dict(layers=[0]), dict(loss=float("nan"))])
def test_metadata_requires_fresh_complete_full_fourth_pass(bad):
    data = packet(video())
    data.update(bad)
    with pytest.raises(ValueError, match="recipe"):
        panel.validate_packet(data, panel.prior_spec(CHECKPOINT, DATASET))


@pytest.mark.parametrize("pin", [panel.prior.HISTORICAL, panel.prior.FRESH, panel.FIRST_DATASET, "bad"])
def test_reject_old_or_partial_dataset_digests(pin):
    with pytest.raises(ValueError, match="independent"):
        panel.prior_spec(CHECKPOINT, pin)


@pytest.mark.parametrize("bad", ["decoder", "missing", "shape", "finite"])
def test_weight_rejections_are_atomic(bad):
    model = video()
    initial = {k: p.clone() for k,p in model.named_parameters()}
    updates = packet(model)["weights"]
    key = sorted(panel.QV)[-1]
    if bad == "decoder":
        updates["decoder.weight"] = torch.ones_like(model.decoder.weight)
    elif bad == "missing":
        del updates[key]
    elif bad == "shape":
        updates[key] = torch.zeros(1)
    else:
        updates[key].fill_(float("nan"))
    with pytest.raises(ValueError):
        panel.install_clean(model, updates)
    assert all(torch.equal(p, initial[k]) for k,p in model.named_parameters())


def cohort():
    rows = []
    for n in range(3):
        for j in range(6):
            text = f"sample{n}{j} " + ("alpha " * (4 if j % 2 == 0 else 8)).strip()
            key = f"TaL80_{n:02}fi_{j:03}_sil"
            rows.append(dict(id=key, reference=text, frames=12-j, sha256=sha256(key.encode()).hexdigest()))
    index, local = panel.prior.panel_rows(rows, "dev")
    return [r for r in index if r["role"] == "fit"], [r for r in index if r["role"] == "check"], local


def test_cycle_uses_one_different_person_once_each_and_rejects_leakage():
    support, held, _ = cohort()
    groups, rotate = panel.people(support, held)
    assert rotate == {"dev_00": "dev_01", "dev_01": "dev_02", "dev_02": "dev_00"}
    assert {len(g) for g in groups.values()} == {4}
    with pytest.raises(ValueError, match="four"):
        panel.people(support[1:], held)
    with pytest.raises(ValueError, match="blinded"):
        panel.people(support, [dict(held[0], reference="leak"), *held[1:]])
    with pytest.raises(ValueError, match="blinded"):
        panel.people(support, [dict(held[0], sha256=support[0]["sha256"]), *held[1:]])


def test_fit_uses_matched_sixteen_steps_per_person_and_no_queries(monkeypatch):
    support, held, _ = cohort()
    samples = support[:4]
    model = SimpleNamespace(video=video(), labels=lambda _: torch.tensor([1, 2]))
    calls = []

    def features(reader, rows):
        assert reader is model and rows == samples
        return {r["path"]: torch.ones(r["frames"], 2) for r in rows}

    def fake_fit(reader, rows, indices, recipe, *, seed, epochs):
        assert reader is model and list(indices) == [0, 1, 2, 3]
        assert epochs == 4 and seed == 42 and len(rows) == 4
        assert all(x is mirror for x, _, mirror in rows)
        calls.append(recipe)
        names = {panel.depth.PROJECTION} | (panel.QV if recipe[3] else set())
        return {k: torch.ones_like(reader.video.get_parameter(k)) for k in names}

    monkeypatch.setattr(panel.few, "features", features)
    monkeypatch.setitem(sys.modules, "personal_study", SimpleNamespace(fit=fake_fit))
    result = panel.fit_one(model, samples)
    assert calls == [("quick", .00125, False, (), 16), ("attention", .00125, False, tuple(range(12)), 16)]
    assert len(result["projection"]) == 1 and len(result["attention"]) == 25
    with pytest.raises(ValueError, match="enrollment"):
        panel.fit_one(model, samples[:3] + held[:1])
    model.labels = lambda _: torch.ones(12, dtype=torch.long)
    with pytest.raises(ValueError, match="alignment"):
        panel.fit_one(model, samples)


def test_rotated_controls_swap_both_components_and_restore_query_weights(monkeypatch):
    support, held, _ = cohort()
    groups, donors = panel.people(support, held)
    model = SimpleNamespace(video=video())
    param = model.video.get_parameter(sorted(panel.QV)[0])
    param.zero_()
    fits = {}
    for n,user in enumerate(groups, start=1):
        proj = panel.depth.PROJECTION
        fits[user] = dict(projection={proj: torch.full_like(param, n)},
                          attention={proj: torch.full_like(param, 10*n),
                                     **{k: torch.full_like(param, 100*n) for k in panel.QV}})
    monkeypatch.setattr(panel.few, "features", lambda m, rows: {r["id"] for r in rows})

    def predict(reader, features, rows, weights, width):
        assert {r["id"] for r in rows} == features and width == 6
        user = rows[0]["user"]
        assert {r["user"] for r in rows} == {user}
        p = int(weights[user][0,0]) if weights else 0
        q = int(param[0,0])
        return [[f"{r['id']} {p} {q}"] for r in rows]

    monkeypatch.setattr(panel.few, "predict", predict)
    result = panel.decode(model, held, fits, donors)
    assert [item["id"] for item in result] == [r["id"] for r in held]
    item = result[0]
    assert [item[k][0] for k in panel.ARMS] == [
        f"{item['id']} {s}" for s in ("0 0", "1 0", "2 0", "10 100", "20 200")]
    assert torch.all(param == 0)

    def interrupted(*args):
        if int(param[0,0]):
            raise RuntimeError("interrupted")
        return predict(*args)

    monkeypatch.setattr(panel.few, "predict", interrupted)
    with pytest.raises(RuntimeError):
        panel.decode(model, held, fits, donors)
    assert torch.all(param == 0)


def test_score_requires_complete_ordered_predictions_and_emits_only_aggregates(tmp_path, monkeypatch):
    support, held, labels = cohort()
    index = support + held
    by_id = {r["id"]: r for r in labels}
    answers = [by_id[r["id"]] for r in index]
    for directory in ("panel-dev", "sealed"):
        (tmp_path / directory).mkdir()
    for file, value, pins in (("panel-dev/index.json", index, panel.prior.PANELS),
                              ("sealed/dev.json", answers, panel.prior.LABELS)):
        payload = panel.prior.encode(value)
        (tmp_path / file).write_bytes(payload)
        monkeypatch.setitem(pins, "dev", sha256(payload).hexdigest())
    monkeypatch.setitem(panel.COUNTS, "dev", (3, 6, 42, 3, 15))
    records = {}
    for backbone in panel.BACKBONES:
        table = []
        for r in held:
            text = by_id[r["id"]]["reference"]
            item = dict(id=r["id"], **{name: ["", text] for name in panel.ARMS})
            if backbone == "clean":
                item["attention"] = [text]
            table.append(item)
        records[backbone] = table
    packet = dict(protocol=panel.protocol("dev", CHECKPOINT, DATASET), predictions=records)
    path = tmp_path / "predictions.json"

    def score():
        path.write_bytes(panel.prior.encode(packet))
        return panel.score(tmp_path, path, "dev", CHECKPOINT, DATASET)

    result = score()
    assert "sample" not in json.dumps(result) and "dev_00" not in json.dumps(result)
    assert result["short"]["words"] == 15 and result["all"]["people"] == 3
    scores = result["all"]["clean"]["scores"]
    assert scores["zero"]["exact_best3"] == 6 and scores["zero"]["deletions"] == 42
    effect = result["all"]["clean"]["comparisons"]["attention_vs_projection"]
    assert effect["delta_errors"] == -42 and effect["speakers_improved"] == 3
    assert effect["exact_gained"] == 6 and effect["exact_sign_flip_p"] == .25
    assert result["all"]["clean_vs_stock"]["attention"]["delta_pp"] == -100
    records["stock"].reverse()
    with pytest.raises(ValueError, match="misordered"):
        score()
    records["stock"].reverse()
    records["stock"][0]["zero"] = []
    with pytest.raises(ValueError, match="Malformed"):
        score()
    packet["protocol"]["shots"] = 12
    with pytest.raises(ValueError, match="provenance"):
        score()


def test_fits_finish_for_both_backbones_before_query_features(monkeypatch):
    support, held, _ = cohort()
    monkeypatch.setitem(panel.COUNTS, "dev", (3, 6, 42, 3, 15))
    monkeypatch.setattr(panel.torch.cuda, "is_available", lambda: True)
    monkeypatch.setattr(panel.torch, "set_num_threads", lambda n: None)
    monkeypatch.setattr(panel.torch, "set_num_interop_threads", lambda n: None)
    monkeypatch.setattr(panel.prior, "panel", lambda root, split: (support, held))
    monkeypatch.setattr(panel.day, "stock", lambda: "stock")
    monkeypatch.setattr(panel, "load_clean", lambda a, b, c, *, balanced: "clean")
    sequence = []

    def mock_fit(reader, inputs):
        assert len(inputs) == 4 and all(r["role"] == "fit" for r in inputs)
        sequence.append((reader, inputs[0]["user"]))
        return {}

    def mock_decode(reader, later, fits, donors):
        assert len(sequence) == 6 and len(set(sequence)) == 6
        assert {u for b,u in sequence if b == reader} == set(fits)
        assert later == held and set(donors.values()) == set(fits)
        return [dict(id=r["id"], **{k: [""] for k in panel.ARMS}) for r in later]

    monkeypatch.setattr(panel, "fit_one", mock_fit)
    monkeypatch.setattr(panel, "decode", mock_decode)
    output = panel.predict("dev", CHECKPOINT, DATASET)
    assert set(output["predictions"]) == {"stock", "clean"}
    assert "sample" not in json.dumps(output)
