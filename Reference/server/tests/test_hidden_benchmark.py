"""Synthetic enrollment, invented transcripts and tiny tensors only."""
from hashlib import sha256
import sys
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import hidden_benchmark as h


def clip(i, person, *, fit=False):
    key = f"enroll_{i}" if fit else f"check_{i}"
    row = dict(id=key, user=person, cohort="dev", role="fit" if fit else "check",
               path=key + ".gray", sha256=sha256(key.encode()).hexdigest(), frames=10-i % 3)
    if fit:
        row["reference"] = "sample " + key
    return row


def panel():
    return ([clip(i, str(i//4), fit=True) for i in range(40)],
            [clip(i, str(i % 10)) for i in range(39)])


def single(split):
    fit = [clip(i, str(i % 3), fit=True) for i in range(24)]
    held = [dict(clip(i, str(i % 4)), session=i % 4) for i in range(h.COUNTS[split][1])]
    if split == "reserve":
        held[0].update(path=None, frames=0, sha256=None)
    return fit, held


def answers():
    return [" ".join(["synthetic"] * n) for n in [8]*5 + [7]*26 + [9]*8]


def packet():
    spec = h.design("dev")
    _, held = panel()
    predictions = []
    for row, text in zip(held, answers(), strict=True):
        item = {arm: ["wrong", text] for arm in spec["arms"]}
        predictions.append(dict(item, id=row["id"], scaled=[text]))
    return dict(design=spec, device="NVIDIA fake", seconds=1., predictions=predictions,
                trace=[dict(fit_seconds=.1, qv4_max_abs_difference=1e-6, max_gain_change=.002)
                       for _ in range(10)])


def test_equal_budget_reader_and_frozen_splits():
    dev = h.design("dev")
    assert (dev["people"], dev["clips"], dev["words"], dev["shots"], dev["updates"]) == (10, 39, 294, 4, 16)
    assert dev["inputs"] == {"index_sha256": h.clean.prior.PANELS["dev"]}
    assert dev["prior"]["checkpoint_sha256"] == h.study.CHECKPOINT
    assert dev["prior"]["dataset_sha256"] == h.study.DATA and "balance_sources" not in dev["prior"]
    assert dev["recipe"]["extra_parameters"] == dict(ordinary=147456, small=73728, scaled=147456)
    assert dev["arms"] == ["ordinary", "small", "scaled", "swapped", "replay"]
    assert h.design("test")["inputs"] != dev["inputs"]
    for split in ("later", "days", "reserve"):
        spec = h.design(split, 77)
        assert spec["shots"] == 24 and spec["updates"] == 96 and spec["recipe"]["seed"] == 77
        assert spec["arms"] == ["ordinary", "small", "scaled", "stock", "replay"]
        assert spec["inputs"]["support_sha256"] == (h.tal.SUPPORT if split == "days" else h.session.SUPPORT)
        assert spec["donor"] is None
    with pytest.raises(ValueError):
        h.design("dev", 1)
    with pytest.raises(ValueError):
        h.design("unknown")


def test_partitions_require_four_distinct_supports_and_blind_checks():
    fit, held = panel()
    groups, donors, checks = h.partition("dev", fit, held)
    assert len(groups) == 10 and donors["9"] == "0"
    assert all(len(rows) == 4 for rows in groups.values())
    assert checks["0"] == sorted(held[::10], key=lambda r: (r["frames"], r["id"]))
    for bad in (dict(reference="leak"), dict(sha256=fit[0]["sha256"]), dict(id=fit[0]["id"])):
        with pytest.raises(ValueError):
            h.partition("dev", fit, [dict(held[0], **bad), *held[1:]])
    with pytest.raises(ValueError):
        h.partition("dev", fit[1:], held)
    fit, held = single("days")
    assert h.partition("days", fit, held) == ({"single": fit}, {}, {"single": held})
    with pytest.raises(ValueError):
        h.partition("days", fit, [dict(held[0], reference="leak"), *held[1:]])


def test_worker_accepts_only_the_pinned_blind_panel(monkeypatch, tmp_path):
    monkeypatch.chdir(tmp_path)
    directory = tmp_path / "panel-dev"
    directory.mkdir()
    notice = b"synthetic notice"
    (directory / "SOURCE.txt").write_bytes(notice)
    monkeypatch.setattr(h.clean.prior, "SILENT_NOTICE", sha256(notice).hexdigest())
    fit, held = panel()
    for n, row in enumerate(fit + held):
        raw = bytes([n]) * (7744 * row["frames"])
        (directory / row["path"]).write_bytes(raw)
        row.update(sha256=sha256(raw).hexdigest(), path="panel-dev/" + row["path"])
    index = h.session.encode(fit + held)
    (directory / "index.json").write_bytes(index)
    monkeypatch.setitem(h.clean.prior.PANELS, "dev", sha256(index).hexdigest())
    assert h.inputs("dev") == (fit, held)
    extra = directory / "answers.json"
    extra.write_bytes(b"[]")
    with pytest.raises(ValueError, match="unexpected files"):
        h.inputs("dev")
    extra.unlink()
    (tmp_path / held[0]["path"]).write_bytes(b"changed pixels")
    with pytest.raises(ValueError, match="fingerprint"):
        h.inputs("dev")


def fake_training(monkeypatch, people):
    """Exercise the full fit/evaluate flow without a real network, files or accelerator."""
    calls = []
    keys = h.clean.QV | {h.depth.PROJECTION}

    def features(model, rows):
        assert all(r["role"] == "fit" for r in rows)
        calls.append(("features", model.name, len(rows)))
        return {r["path"]: torch.full((r["frames"], 2), float(r["user"])) for r in rows}

    def fit(model, rows, arm, *, seed):
        assert all(a is b and len(a) >= 8 and len(y) == 2 for a, y, b in rows)
        assert model.name == "clean" and seed == 42
        calls.append(("compact", arm, len(rows)))
        return SimpleNamespace(arm=arm, owner=int(rows[0][0][0, 0]),
                               scales={"fake": torch.tensor([1.01])} if arm == "scaled" else {})

    def replay(model, rows, indices, recipe, *, seed, epochs):
        assert list(indices) == list(range(len(rows))) and seed == 42 and epochs == 4
        assert recipe == h.clean.RECIPES["attention"]
        calls.append(("replay", model.name, len(rows)))
        return {k: torch.tensor(2.) for k in keys}

    def materialize(model, own, *, donor=None):
        if donor is not None:
            assert own.arm == donor.arm == "scaled" and own.owner != donor.owner
            calls.append(("donor", own.owner, donor.owner))
        return {k: torch.tensor(2.00001) for k in keys}

    def decode(model, rows, weights, *, arms):
        assert sum(x[0] == "compact" for x in calls) == 3*people
        assert sum(x[0] == "replay" for x in calls) == (2 if people == 1 else people)
        assert all(r["role"] == "check" and "reference" not in r for r in rows)
        arm, = arms
        assert set(weights) == {arm} and (model.name == "stock") == (arm == "stock")
        calls.append(("decode", arm, len(rows)))
        return {arm: [[r["id"]] if r["path"] else [""] for r in rows]}

    def reader(name):
        return SimpleNamespace(name=name, video=torch.nn.Linear(1, 1).eval().requires_grad_(False),
                               labels=lambda text: torch.tensor([1, 2]))

    monkeypatch.setattr(h.torch.cuda, "is_available", lambda: True)
    monkeypatch.setattr(h.torch.cuda, "get_device_name", lambda: "NVIDIA fake")
    monkeypatch.setattr(h.torch, "set_num_threads", lambda _: None)
    monkeypatch.setattr(h.torch, "set_num_interop_threads", lambda _: None)
    monkeypatch.setattr(h.depth.few, "features", features)
    monkeypatch.setattr(h.scaling, "fit_compact", fit)
    monkeypatch.setattr(h.scaling, "materialize", materialize)
    monkeypatch.setattr(h.study, "reader", reader)
    monkeypatch.setattr(h.depth, "decode", decode)
    monkeypatch.setitem(sys.modules, "personal_study", SimpleNamespace(fit=replay))
    return calls


def test_all_fits_precede_queries_and_only_next_person_gains_are_swapped(monkeypatch):
    calls = fake_training(monkeypatch, 10)
    monkeypatch.setattr(h.clean.prior, "panel", lambda *_: panel())
    result, = h.predict("dev")
    assert [x[1:] for x in calls if x[0] == "donor"] == [(i, (i+1) % 10) for i in range(10)]
    assert sum(x[0] == "decode" for x in calls) == 50
    assert all(row["qv4_max_abs_difference"] > 0 for row in result["trace"])
    assert [item["id"] for item in result["predictions"]] == [r["id"] for r in panel()[1]]
    assert all(item["scaled"] == [item["id"]] for item in result["predictions"])


def test_frozen_soni_support_is_shared_and_untracked_reserve_stays_empty(monkeypatch):
    calls = fake_training(monkeypatch, 1)
    monkeypatch.setattr(h.cohort, "reserve", lambda: single("reserve"))
    monkeypatch.setattr(h.cohort, "blind_extra", lambda _: single("later")[1])
    later, reserve = h.predict("later", also_reserve=True)
    assert later["trace"] is reserve["trace"]
    assert [c for c in calls if c[0] == "features"] == [("features", "clean", 24), ("features", "stock", 24)]
    assert len(later["predictions"]) == 300 and len(reserve["predictions"]) == 200
    assert not any(c[0] == "donor" for c in calls)
    assert all(reserve["predictions"][0][k] == [""] for k in reserve["design"]["arms"])
    reserve["predictions"][0]["ordinary"] = ["guessed"]
    with pytest.raises(ValueError, match="failed track"):
        h.parse(reserve, h.design("reserve"), single("reserve")[1])


def test_fit_must_restore_the_reader(monkeypatch):
    fake_training(monkeypatch, 1)
    model = h.study.reader("clean")
    previous = h.reference

    def bad_fit(*args):
        model.video.weight.add_(1)
        return previous(*args)

    monkeypatch.setattr(h, "reference", bad_fit)
    with pytest.raises(ValueError, match="changed the reader"):
        h.prepare(model, None, {"one": panel()[0][:4]}, 42)
    with pytest.raises(ValueError, match="enrollment"):
        h.examples(model, panel()[1][:4])


@pytest.mark.parametrize("bad", ["device", "seed", "order", "missing", "trace", "nan", "extra", "duplicate"])
def test_score_rejects_incomplete_or_changed_packet_before_opening_local_key(monkeypatch, tmp_path, bad):
    data = packet()
    if bad == "device":
        data["device"] = "cpu"
    if bad == "seed":
        data["design"]["recipe"]["seed"] = 7
    if bad == "order":
        data["predictions"].reverse()
    if bad == "missing":
        del data["predictions"][-1]["small"]
    if bad == "trace":
        data["trace"][0]["max_gain_change"] = 0
    if bad == "extra":
        data["predictions"][0]["reference"] = "leaked"
    raw = h.session.encode(data)
    if bad == "duplicate":
        raw = b'{"seconds":1,' + raw[1:]
    if bad == "nan":
        raw = raw.replace(b'"seconds":1.0', b'"seconds":NaN')
    path = tmp_path / "predictions.json"
    path.write_bytes(raw)
    monkeypatch.setattr(h, "inputs", lambda *_: panel())
    monkeypatch.setattr(h, "references", lambda *_: pytest.fail("premature reference access"))
    with pytest.raises(ValueError):
        h.score(tmp_path, path, "dev")


def test_local_score_redacts_text_and_gates_on_first_choices(monkeypatch, tmp_path):
    # Exercise the real local path layout, digest checks and ID matching with invented keys.
    fit, held = panel()
    index = fit + held
    sealed = ([dict(id=r["id"], reference=r["reference"]) for r in fit] +
              [dict(id=r["id"], reference=s) for r, s in zip(held, answers(), strict=True)])
    for name, values, pins in (("panel-dev/index.json", index, h.clean.prior.PANELS),
                               ("sealed/dev.json", sealed, h.clean.prior.LABELS)):
        target = tmp_path / "clean-prior" / name
        target.parent.mkdir(parents=True)
        raw = h.session.encode(values)
        target.write_bytes(raw)
        monkeypatch.setitem(pins, "dev", sha256(raw).hexdigest())
    data = packet()
    path = tmp_path / "predictions.json"
    path.write_bytes(h.session.encode(data))
    report = h.score(tmp_path, path, "dev")
    assert report["advance"] and report["replay_first_changed"] == 0
    assert report["predictions_sha256"] == sha256(path.read_bytes()).hexdigest()
    assert report["all"]["scores"]["ordinary"]["errors"] == 294
    assert report["all"]["scores"]["ordinary"]["best3"] == 0
    assert report["all"]["scores"]["scaled"]["exact"] == 39
    assert report["short"]["words"] == 222
    change = report["all"]["comparisons"]["scaled_vs_ordinary"]
    assert change["delta_errors"] == -294 and change["speakers_improved"] == 10
    assert change["exact_gained"] == 39 and change["exact_lost"] == 0
    assert b"synthetic" not in h.session.encode(report) and b"check_0" not in h.session.encode(report)
    assert not h.advances("dev", report["all"], 1)
    for control in ("small", "swapped", "ordinary"):
        report["all"]["scores"][control]["errors"] = 0
        assert not h.advances("dev", report["all"], 0)
        report["all"]["scores"][control]["errors"] = 294
    change["speakers_hurt"] = 10
    assert not h.advances("dev", report["all"], 0)
    (tmp_path / "clean-prior/sealed/dev.json").write_bytes(b"[]")
    with pytest.raises(ValueError):
        h.score(tmp_path, path, "dev")


def test_sessions_count_untracked_as_deletions_and_use_distinct_transfer_thresholds():
    _, held = single("reserve")
    outputs = {a: [[""], ["a b c"]] for a in h.design("reserve")["arms"]}
    panel = h.summary("reserve", held[:2], ["a b", "a b c"], outputs, [0, 1])
    assert panel["scores"]["scaled"]["deletions"] == 2
    assert panel["unit"] == "session" and panel["groups"] == 2
    assert "sessions_improved" in panel["comparisons"]["scaled_vs_stock"]
    scores = panel["scores"]
    scores["ordinary"]["errors"] = scores["stock"]["errors"] = 27
    scores["small"]["errors"] = 3
    assert h.advances("later", panel, 0)
    scores["stock"]["errors"] -= 1
    assert not h.advances("later", panel, 0)
    assert h.advances("days", panel, 0)
    scores["stock"]["exact"] += 1
    assert not h.advances("days", panel, 0)
