"""Synthetic public-style IDs and invented labels only. Never read evaluation transcripts."""
from collections import Counter

import pytest

from prime import chronological_dose as study


def row(n, j, source="specialist"):
    i = (n-1)*50+j
    key = f"train_{i:05}"
    r = dict(id=key, role="fit", source=source, session=n, path=key+".gray", frames=5,
             reference=f"this example has number {i}", sha256=study.digest(key.encode()),
             view={"specialist": "native", "support": "smoothed", "short": "mediapipe"}[source],
             start_ms=j*1000, end_ms=j*1000+200)
    if source == "support":
        r.update(native_sha256=study.digest(("raw"+key).encode()))
    return r


def recordings():
    original = [row(n, j) for n in range(1, 29) for j in range(50 if n <= 24 else 12)]
    fit = [row(n, j, "support") for j in range(6) for n in (72, 71, 70, 73)]
    short = [row(n, j, "short") for n in range(40, 61) for j in range(15 if n < 46 else 14)]
    return original[::-1] + fit + short[::-1]


def test_primary_preserves_original_corpus_and_prefixes_never_receive_future_clips():
    bank = recordings()
    whole = study.select(bank, 1248)
    assert whole == bank[:1248][::-1]
    assert study.select(bank, 1248, "specialist") == bank[:1248]
    for n in study.DOSES:
        prefix = study.select(bank, n)
        assert prefix == whole[:n] == study.select(bank[::-1], n)
        blocks = list(study.blocks(bank, n))
        assert len(blocks) == n // 24 and all(len(batch) == 24 for batch in blocks)
        assert [r for block in blocks for r in block] == prefix
    # Within each session use the timestamp, even if IDs were interleaved.
    whole[0]["start_ms"] = 1500
    assert study.select(whole, 24)[0]["id"] == "train_00001"


@pytest.mark.parametrize("arm,limit", [("repeat24", 24), ("repeat48", 48)])
def test_repetition_matches_every_count_and_keeps_only_first_session(arm, limit):
    bank = recordings()
    for n in study.DOSES:
        rows = study.select(bank, n, arm)
        assert len(rows) == n
        assert len(study.unique(rows)) == min(n, limit)
        assert set(Counter(r["id"] for r in rows).values()) == {max(1, n//limit)}
        assert {r["session"] for r in rows} == {1}
        assert rows == study.select(bank, 1248, arm)[:n]
    with pytest.raises(ValueError, match="first-session"):
        study.select([r for r in bank if int(r["id"][-4:]) % 50 < 8], 96, arm)


def test_enrollment_views_are_matched_and_short_first_is_a_separate_control():
    bank = recordings()
    native = study.select(bank, 1248, "enrolled_native")
    smooth = study.select(bank, 1248, "enrolled")
    assert [r["id"] for r in native] == [r["id"] for r in smooth]
    assert native[24:] == smooth[24:]
    for a, b in zip(native[:24], smooth[:24], strict=True):
        assert a["view"] == "native" and b["view"] == "smoothed"
        assert a["reference"] == b["reference"] and a["frames"] == b["frames"]
        assert a["path"] == "native_"+b["path"] and a["sha256"] == b["native_sha256"]
    with pytest.raises(ValueError, match="Mixed views"):
        study.unique([native[0], smooth[0]])
    mixed = study.select(bank, 1248, "short_first")
    assert mixed[:24] == smooth[:24]
    assert study.coverage(mixed)["views"] == {"native":924, "mediapipe":300, "smoothed":24}
    assert len({r["session"] for r in study.select(bank,24,"diverse")}) == 24
    assert {r["id"] for r in study.select(bank,1248,"diverse")} == {r["id"] for r in bank[:1248]}


@pytest.mark.parametrize("fault", ["reference", "holdout", "id", "session", "hash", "labeled", "source"])
def test_checks_are_namespace_aware_and_exclude_all_views(fault):
    rows = [row(17, 0), row(18, 0, "support")]
    held = [dict(id="test_00800", session=17, sha256="a"*64)]
    study.verify_separation(rows, held)
    if fault == "reference":
        rows[1]["reference"] = rows[0]["reference"].upper().replace(" ", "_-") + "!"
    elif fault == "holdout":
        rows[0] = row(29, 46)  # the single previously identified train/eval text collision
    elif fault == "id":
        held[0].update(id=rows[0]["id"])
    elif fault == "session":
        held[0].update(id="train_00801")
    elif fault == "hash":
        held[0].update(sha256=rows[1]["native_sha256"])
    elif fault == "labeled":
        held[0].update(reference="must stay local")
    else:
        rows.append(row(17,1,"short"))
    with pytest.raises(ValueError):
        study.verify_separation(rows, held)


def test_unsupported_counts_and_truncated_specialist():
    for count, arm in ((25,"chronological"), (24,"specialist"), (48,"guess"), (1248,"specialist")):
        with pytest.raises(ValueError):
            study.select([row(1,0)], count, arm)


def test_verified_worker_load_subset_and_closed_inventory(tmp_path, monkeypatch):
    rows = [row(1,j) for j in range(48)]
    root = tmp_path / "dose"
    root.mkdir()
    for j, rec in enumerate(rows):
        data = bytes([j])*7744*5
        (root / rec["path"]).write_bytes(data)
        rec["sha256"] = study.digest(data)
    payload = study.encode(rows)
    monkeypatch.setattr(study, "INDEX", study.digest(payload))
    monkeypatch.setattr(study, "validate", lambda bank: None)
    (root / "index.json").write_bytes(payload)
    (root / "manifest.json").write_bytes(study.historical_manifest(rows))
    (root / "SOURCE.txt").write_bytes(study.SOURCE)
    assert len(study.load(root)) == 48
    out = tmp_path / "subset"
    report = study.materialize(root,out,24)
    assert (out / "manifest.json").read_bytes() == study.historical_manifest(rows[:24])
    assert report["dataset_sha256"] == study.fingerprint(rows[:24])
    assert all((out / r["path"]).samefile(root / r["path"]) for r in rows[:24])
    with pytest.raises(ValueError, match="schedule"):
        study.materialize(root,tmp_path / "copy",48,"repeat24")
    with pytest.raises(ValueError, match="fresh"):
        study.materialize(root,out,24)
    extra = root / "test.json"
    extra.write_text("[]")
    with pytest.raises(ValueError, match="Additional"):
        study.load(root)
    extra.unlink()
    first = root / rows[0]["path"]
    first.write_bytes(b"z"*7744*5)
    with pytest.raises(ValueError, match="Changed training crop"):
        study.load(root)
    first.unlink()
    with pytest.raises(ValueError, match="missing"):
        study.load(root)


def test_full_manifest_requires_all_three_sources_and_fixed_order(monkeypatch):
    rows = recordings()
    monkeypatch.setattr(study, "INDEX", study.digest(study.encode(rows)))
    monkeypatch.setattr(study, "MANIFEST", study.digest(study.historical_manifest(rows)))
    monkeypatch.setattr(study, "DATASET", study.fingerprint(rows[:1248]))
    monkeypatch.setattr(study, "NATIVE", study.aggregate(
        r["native_sha256"] for r in rows if r["source"] == "support"))
    monkeypatch.setattr(study, "COVERAGE", study.digest(study.encode(study.summaries(rows))))
    study.validate(rows)
    with pytest.raises(ValueError, match="cohort"):
        study.validate(rows[::-1])
    with pytest.raises(ValueError, match="cohort"):
        study.validate(rows[:-1])
    monkeypatch.setattr(study, "COVERAGE", "f"*64)
    with pytest.raises(ValueError, match="schedule"):
        study.validate(rows)
