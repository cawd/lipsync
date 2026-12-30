"""All prompts, video payloads and calibration sets are synthetic."""
from pathlib import Path
import sys

import pytest

from prime import clean_prior as prior
from prime import pool_schedule


def crop(i):
    return bytes([i]) * 7744 * 5


def sample(i, mode="sil", user="01fi"):
    return dict(id=f"TaL80_{user}_{i:03}_{mode}", reference=f"synthetic {i}",
                sha256=prior.digest(crop(i)), frames=5)


@pytest.mark.parametrize("fault", ["user", "first", "text", "duplicate", "mode", "held"])
def test_exclusions_cover_person_normalized_reference_and_crop(fault):
    primary, voiced, reserved = sample(1), sample(2, "aud"), sample(3, user="02fe")
    assert prior.verify_selection([primary], [voiced], [reserved], {"02fe"}) == [reserved["sha256"]]
    if fault == "user":
        voiced["id"] = "TaL80_02fe_002_aud"
    elif fault == "first":
        voiced["id"] = "TaL1_day4_002_aud"
    elif fault == "text":
        voiced["reference"] = "Syn_theTIC-3!"
    elif fault == "duplicate":
        voiced.update(sha256=primary["sha256"])
    elif fault == "mode":
        voiced.update(id="TaL80_01fi_002_sil")
    else:
        voiced.update(sha256=reserved["sha256"])
    with pytest.raises(ValueError):
        prior.verify_selection([primary], [voiced], [reserved], {"02fe"})


@pytest.fixture
def cohort(tmp_path, monkeypatch):
    public = tmp_path / "public"
    tal = public / "tal"
    tal.mkdir(parents=True)
    credit = b"example\n"
    (tal / "SOURCE.txt").write_bytes(credit)
    (tmp_path / "pooled").mkdir()
    (tmp_path / "pooled/auxiliary-SOURCE.txt").write_bytes(credit)
    notice = credit + b"\n" + credit + (
        b"\nTaL80 only. Training excludes TaL1 people and prompts. Keep public research credits.\n")
    for name, value in (("PILOT", tmp_path), ("SILENT_NOTICE", prior.digest(credit)),
                        ("SOURCE", prior.digest(credit)), ("NOTICE", prior.digest(notice)),
                        ("FIRST", 1), ("TOTAL", 4)):
        monkeypatch.setattr(prior, name, value)
    panels, labels, reserved = {}, {}, []
    for split, start, user in (("dev", 10, "02fe"), ("test", 20, "03fs")):
        rows = [sample(i, user=user) for i in range(start, start+6)]
        reserved.extend(rows)
        panels[split], labels[split] = prior.panel_rows(rows[::-1], split)
        monkeypatch.setitem(prior.PANELS, split, prior.digest(prior.encode(panels[split])))
        monkeypatch.setitem(prior.LABELS, split, prior.digest(prior.encode(labels[split])))
    primary = [sample(1)]
    voiced = [sample(i, "aud") for i in range(2, 6)]
    for row in voiced[1:]:
        del row["sha256"], row["frames"]
    veto = prior.verify_selection(primary, voiced, reserved, {"02fe", "03fs"})
    plan = dict(version=1, silent=primary, voiced=voiced, excluded_crop_hashes=veto)
    monkeypatch.setattr(prior, "PLAN", prior.digest(prior.encode(plan)))
    monkeypatch.setattr(prior, "build", lambda inputs: (plan, panels, labels, {}))
    for row in reserved + primary:
        (tal / (row["id"] + ".gray")).write_bytes(crop(int(row["id"].split("_")[2])))
    root = tmp_path / "study"
    prior.stage(public, root, link=True)
    refresh = root / "refresh"
    refresh.mkdir()
    (refresh / (voiced[0]["id"] + ".gray")).write_bytes(crop(2))
    # The first item must be reused from refresh/. Only new items have source files.
    for i, row in enumerate(voiced[1:], 3):
        path = root / "cache/TaL80" / (prior.relative(row) + ".mp4")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(crop(i))
        path.with_suffix(".txt").write_text(row["reference"] + "\nrecorded on day 1\n")
    sizes = [str((root / "cache/TaL80" / p).stat().st_size)
             for p in (root / "stage/extra.txt").read_text().splitlines()]
    monkeypatch.setitem(prior.SIZES, "extra", prior.digest(",".join(sizes).encode()))
    monkeypatch.setattr(prior, "resampler", lambda path: Path.read_bytes)
    return root


def test_panel_uses_first_four_and_keeps_all_later_references_local(cohort):
    fit, held = prior.panel(cohort, "dev")
    assert [r["reference"] for r in fit] == [f"synthetic {i}" for i in range(10, 14)]
    assert len(held) == 2 and all("reference" not in r for r in held)
    assert prior.panel_references(cohort, "dev", held) == ["synthetic 14", "synthetic 15"]
    with pytest.raises(ValueError, match="order"):
        prior.panel_references(cohort, "dev", held[::-1])
    for subdir in ("stage", "silent", "panel-dev", "panel-test"):
        for path in (cohort / subdir).iterdir():
            if path.suffix == ".gray":
                assert path.stat().st_nlink == 2
            else:
                assert b"synthetic 14" not in path.read_bytes() and b"synthetic 24" not in path.read_bytes()
    (cohort / "panel-dev/key.json").write_bytes(b"[]")
    with pytest.raises(ValueError, match="unexpected files"):
        prior.panel(cohort, "dev")


def prepare(root):
    return prior.materialize(prior.read_plan(root), root, "all", root / "refresh")


def test_candidate_lists_raw_import_and_exact_corpus_verification(cohort):
    plan = prior.read_plan(cohort)
    assert (cohort / "stage/first.txt").read_text().splitlines() == ["01fi/002_aud.txt", "01fi/002_aud.mp4"]
    assert len((cohort / "stage/extra.txt").read_text().splitlines()) == 6
    report = prepare(cohort)
    assert report["unique_voiced"] == 4
    assert prior.verify(cohort, "all", report["dataset_sha256"]) == report
    with pytest.raises(ValueError, match="reviewed digest"):
        prior.verify(cohort, "all", "a"*64)
    file = cohort / "prepared/auxiliary/TaL80_01fi_005_aud.gray"
    file.write_bytes(crop(60))
    with pytest.raises(ValueError, match="fingerprint"):
        prior.verify(cohort, "all")
    plan["voiced"][1].update(reference="replaced")
    with pytest.raises(ValueError, match="Unapproved plan"):
        prior.materialize(plan, cohort, "all")


@pytest.mark.parametrize("fault", ["prompt", "repeat", "held", "missing", "size", "list", "cache"])
def test_refuse_partial_or_tampered_upload(cohort, fault):
    source = cohort / "cache/TaL80/01fi/003_aud.mp4"
    if fault == "prompt":
        source.with_suffix(".txt").write_text("synthetic 9\nrecorded on day 1\n")
    elif fault == "repeat":
        source.write_bytes(crop(2))
    elif fault == "held":
        source.write_bytes(crop(14))
    elif fault == "missing":
        source.unlink()
    elif fault == "size":
        source.write_bytes(b"short")
    elif fault == "list":
        (cohort / "stage/all.txt").write_text("unexpected.mp4")
    else:
        (cohort / "refresh/TaL80_01fi_002_aud.gray").write_bytes(crop(99))
    with pytest.raises(ValueError):
        prepare(cohort)
    assert not (cohort / "prepared").exists()


def test_training_adapter_verifies_only_approved_directories_and_restores_on_failure(cohort, monkeypatch):
    report = prepare(cohort)
    (cohort / "base.pth").write_bytes(b"stock")
    monkeypatch.setattr(prior, "BASE", prior.digest(b"stock"))
    # report.json binds the base hash and must be reissued for this synthetic base.
    report["base"] = prior.BASE
    (cohort / "prepared/report.json").write_bytes(prior.encode(report))
    original, arguments = pool_schedule.validate_sources, sys.argv
    with pytest.raises(ValueError, match="Unapproved source"):
        with prior.training_sources(cohort, "all", report["dataset_sha256"]):
            from pool_schedule import validate_sources
            assert "--init-public" not in sys.argv and "--auxiliary" in sys.argv
            validate_sources(cohort / "silent", cohort / "prepared/auxiliary")
            validate_sources(cohort / "panel-test", cohort / "prepared/auxiliary")
    assert sys.argv is arguments and pool_schedule.validate_sources is original


def test_all_schedule_covers_every_voiced_clip_once():
    primary, extra = list(range(455)), list(range(455, 455+8320))
    quota = prior.quota_for("all")
    passes = [pool_schedule.epoch_rows(primary, extra, epoch, 42, quota) for epoch in range(1, 5)]
    assert all(batch[:455] == primary for batch in passes)
    assert sorted(clip for batch in passes for clip in batch[455:]) == extra
    assert sum((len(batch)+5)//6 for batch in passes) == 1692
    assert prior.quota_for("first") == 1000


def test_pool_bounds_keep_original_order_and_exact_hashes(cohort, monkeypatch):
    batches = []

    class SingleCorePool:
        """Exercise the scheduling path without running concurrent decoders on the host."""
        def __init__(self, max_workers, mp_context, initializer):
            assert max_workers == 4
            assert mp_context.get_start_method() == "spawn" and initializer is prior.worker_init

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def map(self, call, jobs, chunksize):
            assert chunksize == 1
            batches.append(len(jobs))
            # Simulate completion in reverse order and the executor's ordered map contract.
            return list(reversed([call(job) for job in reversed(jobs)]))

    monkeypatch.setattr(prior, "ProcessPoolExecutor", SingleCorePool)
    plan = prior.read_plan(cohort)
    extra = prior.materialize(plan, cohort, "all", cohort / "refresh", workers=4)
    assert extra["dataset_sha256"] == prior.combined(plan["silent"], [sample(i, "aud") for i in range(2, 6)])
    assert prior.verify(cohort, "all") == extra
    monkeypatch.setattr(prior, "convert_one", lambda job: job[-1])
    assert list(prior.converted(None, None, list(range(19)), 4)) == list(range(19))
    assert batches == [3, 8, 8, 3]
    for n in (0, 5, True):
        with pytest.raises(ValueError, match="workers"):
            list(prior.converted(None, None, [], n))


def test_out_of_order_pool_metadata_never_published(cohort, monkeypatch):
    def mixed(cache, aux, rows, workers):
        for row in reversed(rows):
            yield prior.convert_one((cache, aux, row))

    monkeypatch.setattr(prior, "converted", mixed)
    with pytest.raises(ValueError, match="order"):
        prepare(cohort)
    assert not (cohort / "prepared").exists()
