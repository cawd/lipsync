"""Disposable queues, databases and calibration only. Never run against a live speaker."""

import json
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4

import pytest

import mac_learn
from calibration import PROMPTS
from corrections import remember, training_samples
from samples import FRAME_BYTES, save_sample, speaker_dir


@pytest.fixture
def local(monkeypatch, tmp_path):
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path / "Safari"))
    source = speaker_dir("parker")
    root = tmp_path / "Learning"
    monkeypatch.setattr(mac_learn, "train", lambda *_: pytest.fail("Unexpected training"))
    monkeypatch.setattr(mac_learn, "publish_projection", lambda *_: pytest.fail("Unexpected publish"))
    return root, source


def frames(value):
    return bytes([value]) * (5 * FRAME_BYTES)


def enqueue(root, value, phrase="Good morning"):
    directory = root / "pending" / str(uuid4()).upper()
    directory.mkdir(parents=True)
    (directory / "metadata.json").write_text(json.dumps({"phrase": phrase, "original": "Good moving"}))
    (directory / "frames.gray").write_bytes(frames(value))
    return directory


def calibrate():
    for i, prompt in enumerate(PROMPTS):
        save_sample("parker", i, prompt, frames(i))


@pytest.mark.parametrize("winner", ["new", "stock", "previous"])
def test_worker_isolated_bootstrap_and_coalescing(local, monkeypatch, winner):
    root, source = local
    calibrate()
    (source / "adapter.pt").write_bytes(b"previous")
    remember("parker", "Good", "Good afternoon", frames(111))
    source_before = {f.name: f.read_bytes() for f in source.iterdir()}
    for i in (112, 113):
        enqueue(root, i)
    calls = []
    exports = []
    expected = {"selected": winner, "words": 5, "stock": 2, "active": 1, "candidate": 1}

    def trainer(speaker, epochs, progress):
        assert epochs == 4 and speaker_dir(speaker) == root / "parker"
        assert (speaker_dir(speaker) / "adapter.pt").read_bytes() == b"previous"
        progress("Learning")
        assert json.loads((root / "status.json").read_text())["state"] == "learning"
        calls.append([clip[0] for _, clip in training_samples(speaker)])
        if len(calls) == 1:
            enqueue(root, 114)
            enqueue(root, 115)
        return expected

    monkeypatch.setattr(mac_learn, "train", trainer)
    monkeypatch.setattr(mac_learn, "publish_projection", exports.append)
    with ThreadPoolExecutor(max_workers=3) as pool:
        reports = list(pool.map(lambda _: mac_learn.run(root, source), range(3)))
    assert reports == [json.loads((root / "status.json").read_text())] * 3
    assert reports[0]["state"] == "ready" and reports[0]["result"] == expected
    assert list(map(sorted, calls)) == [[111, 112, 113], [111, 112, 113, 114, 115]]
    assert exports == [root, root]
    assert not mac_learn.pending(root)
    assert speaker_dir("parker") == source
    assert {f.name: f.read_bytes() for f in source.iterdir()} == source_before


def test_worker_persists_until_calibration_then_retries_failed_export(local, monkeypatch):
    root, source = local
    enqueue(root, 101)
    enqueue(root, 101)
    report = mac_learn.run(root, source)
    assert report["state"] == "waiting" and not mac_learn.pending(root)
    with mac_learn.workspace(root):
        assert training_samples("parker") == [("Good morning", frames(101))]
    calibrate()

    def failed_export(_):
        raise IOError("Private phrase should never appear in diagnostics")

    monkeypatch.setattr(mac_learn, "train", lambda *_: {"selected": "new"})
    monkeypatch.setattr(mac_learn, "publish_projection", failed_export)
    (root / "projection.bin").write_bytes(b"before")
    report = mac_learn.run(root, source)
    assert report["state"] == "failed" and "Private" not in report["message"]
    assert (root / "projection.bin").read_bytes() == b"before"
    monkeypatch.setattr(mac_learn, "publish_projection", lambda folder:
                        (folder / "projection.bin").write_bytes(b"after"))
    assert mac_learn.run(root, source)["state"] == "ready"
    assert (root / "projection.bin").read_bytes() == b"after"
    assert not (root / ".needs-training").exists()


def test_worker_preserves_bad_inputs_without_training(local):
    root, source = local
    calibrate()
    invalid = enqueue(root, 102, "  ")
    short = enqueue(root, 103)
    (short / "frames.gray").write_bytes(b"short")
    linked = enqueue(root, 104)
    (linked / "metadata.json").unlink()
    (linked / "metadata.json").symlink_to(invalid / "metadata.json")
    report = mac_learn.run(root, source)
    assert report["state"] == "failed"
    assert set(mac_learn.pending(root)) == {invalid, short, linked}
    assert not (root / ".needs-training").exists()


def test_optimize_reuses_existing_data_without_a_new_save(local, monkeypatch):
    root, source = local
    calibrate()
    calls = []
    def trial(speaker, epochs, progress, *, cache_dir, whole_phrases, native_check):
        assert native_check is mac_learn.native_check
        assert whole_phrases and epochs == 4 and speaker == "parker"
        assert cache_dir == root / "parker/training-cache"
        calls.append(speaker)
        return {"selected": "previous", "words": 10, "stock": 5, "active": 2, "candidate": 3}
    monkeypatch.setattr(mac_learn, "train_adapter", trial)
    monkeypatch.setattr(mac_learn, "publish_projection", lambda _: None)
    report = mac_learn.run(root, source, optimize=True)
    assert report["state"] == "ready" and report["result"]["selected"] == "previous"
    assert mac_learn.run(root, source) == report
    assert calls == ["parker"]
