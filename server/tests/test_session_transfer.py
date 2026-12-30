"""Synthetic fixtures only. No real prompts, clips, fitting or prediction."""
from hashlib import sha256
import json
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import session_transfer as study


def fingerprint(value):
    return sha256(study.encode(value)).hexdigest()


@pytest.fixture
def cohort(monkeypatch):
    def row(role, n):
        key = ("train" if role == "fit" else "test") + f"_{n:05}"
        session = n // 50 + 1
        return dict(id=key, role=role, path=f"reserve/{key}.gray", frames=5 + n % 4, view="smoothed",
                    cohort="soni", session=session, user=str(session), sha256=fingerprint(key))
    fit = [dict(row("fit", n), reference=f"synthetic enrollment {n}") for n in range(24)]
    held = [row("check", n) for n in range(800, 1000)]
    held[3].update(path=None, frames=0, sha256=None)
    monkeypatch.setattr(study, "SUPPORT", fingerprint(fit))
    return fit, held


def test_fixed_nested_schedules_reject_any_altered_order_or_held_record(cohort):
    fit, held = cohort
    schedules = study.support(fit)
    assert schedules["repeat12"] == fit[:12] * 2
    assert schedules["unique24"] == fit
    assert all(len(rows) * 4 == 96 for rows in schedules.values())
    for wrong in (fit[::-1], fit[:-1] + held[:1], fit + held, fit[1:] + fit[:1]):
        with pytest.raises(ValueError, match="support"):
            study.support(wrong)


@pytest.mark.parametrize("damage", [
    {"reference": "bad"}, {"role": "fit"}, {"path": "../private.gray"},
    {"frames": 0}, {"session": 1}, {"sha256": fingerprint("train_00000")},
])
def test_check_rows_require_order_identity_no_labels_and_disjoint_frames(cohort, damage):
    fit, held = cohort
    assert study.split(fit + held) == (fit, held)
    held[0].update(damage)
    with pytest.raises(ValueError):
        study.split(fit + held)


def test_both_fits_precede_any_held_features_and_share_raw_lm_inputs(tmp_path, monkeypatch, cohort):
    fit, held = cohort
    root = tmp_path / "reserve"
    root.mkdir()
    monkeypatch.chdir(tmp_path)
    (root / "index.json").write_bytes(study.encode(fit + held))
    (root / "SOURCE.txt").write_bytes(b"mock")
    monkeypatch.setattr(study, "SOURCE", sha256(b"mock").hexdigest())
    for row in fit + held:
        if row["path"]:
            with (tmp_path / row["path"]).open("wb") as file:
                file.truncate(row["frames"] * 7744)
    model = SimpleNamespace(video=SimpleNamespace(proj_encoder=torch.nn.Linear(1, 1)), tokens=[])
    monkeypatch.setattr(torch.cuda, "is_available", lambda: True)
    monkeypatch.setattr(torch, "set_num_threads", lambda _: None)
    monkeypatch.setattr(torch, "set_num_interop_threads", lambda _: None)
    monkeypatch.setattr(study.fusion, "visual_model", lambda: model)
    monkeypatch.setattr(study.fusion, "load_lm", lambda path: SimpleNamespace(cuda=lambda: "lm"))
    monkeypatch.setattr(study.fusion, "with_lm", lambda video, lm: (video, lm))
    events = []

    def features(reader, rows):
        assert reader is model
        if not events:
            assert rows == fit
            events.append("support")
        else:
            assert events == ["support", 12, 24]
            assert all("reference" not in r and r["role"] == "check" for r in rows)
            assert len(rows) == 199
            events.append("checks")
        return {r["path"]: r["frames"] for r in rows}

    def learn(reader, clips, rows):
        assert set(clips) == {r["path"] for r in rows}
        assert len(rows) == 24 and all(r in fit for r in rows)
        events.append(len(clips))
        return torch.tensor([[float(len(clips))]])

    def predict(reader, clips, rows, overrides, width):
        assert len(clips) == 199 and width == 6
        assert [r["frames"] for r in rows] == sorted(clips.values())
        assert all("reference" not in r for r in rows)
        arm = 0 if not overrides else int(overrides["17"].item())
        events.append((arm, "raw" if reader is model else "lm"))
        return [[r["id"]] for r in rows]

    monkeypatch.setattr(study.few, "features", features)
    monkeypatch.setattr(study.few, "learn", learn)
    monkeypatch.setattr(study.few, "predict", predict)
    result = study.predict(fingerprint(fit + held))
    assert events == ["support", 12, 24, "checks"] + [(n, mode) for n in (0, 12, 24) for mode in ("raw", "lm")]
    assert result["protocol"]["lm_weight"] == .3
    for predictions in result["predictions"].values():
        assert predictions == [[r["id"]] if r["path"] else [""] for r in held]
    assert b"synthetic enrollment" not in study.encode(result)
    (root / "answers.json").write_bytes(b"unexpected")
    with pytest.raises(ValueError, match="extra files"):
        study.predict(fingerprint(fit + held))


def test_anonymous_local_summary_preserves_failures_and_paired_contrasts(tmp_path, monkeypatch, cohort):
    fit, held = cohort
    (tmp_path / "index.json").write_bytes(study.encode(fit + held))
    sealed = tmp_path / "sealed"
    sealed.mkdir()
    counts = []
    for n, total, short in ((6, 784, 41), (15, 648, 98), (15, 633, 104), (6, 801, 43)):
        for clips, words in ((n, short), (50-n, total-short)):
            q, r = divmod(words, clips)
            counts.extend([q + (i < r) for i in range(clips)])
    refs = [dict(id=r["id"], reference=" ".join(["syntheticsecret"] * n))
            for r, n in zip(held, counts, strict=True)]
    short_ids = [r["id"] for r, n in zip(held, counts, strict=True) if 5 <= n <= 8]
    for name, value, attr in (("manifest.json", refs, "ANSWERS"), ("short-ids.json", short_ids, "SHORT")):
        (sealed / name).write_bytes(study.encode(value))
        monkeypatch.setattr(study, attr, fingerprint(value))
    paths = {k: [[""]] * 200 for k in study.KEYS}
    for i in (0, 50, 100, 150):
        paths["unique24_raw"][i] = [refs[i]["reference"]]
    data = dict(protocol=study.protocol(fingerprint(fit + held)), predictions=paths)
    path = tmp_path / "predictions.json"
    path.write_bytes(study.encode(data))
    report = study.score(tmp_path, path)
    assert report["all"]["words"] == 2866 and report["short"]["words"] == 286
    assert report["all"]["failures"] == report["short"]["failures"] == 1
    assert report["all"]["scores"]["zero_raw"]["deletions"] == 2866
    assert report["short"]["scores"]["unique24_raw"]["exact"] == 4
    assert report["all"]["by_session"][17]["zero_lm"]["words"] == 784
    for group in ("all", "short"):
        result = report[group]["comparisons"][report["primary"]]
        assert result["sessions_improved"] == result["exact_gained"] == 4
        assert result["exact_sign_flip_p"] == .125
        assert result["delta_pp"] < 0
    encoded = study.encode(report)
    assert all(t not in encoded for t in (b"syntheticsecret", b"enrollment", b"test_008", b"reference"))
    paths["zero_raw"][3] = ["not blank"]
    with pytest.raises(ValueError, match="failed track"):
        study.validate(paths, held)
    paths.pop("zero_raw")
    with pytest.raises(ValueError, match="Incomplete"):
        study.validate(paths, held)
    data["protocol"]["lm_weight"] = .2
    path.write_bytes(study.encode(data))
    with pytest.raises(ValueError, match="provenance"):
        study.score(tmp_path, path)
