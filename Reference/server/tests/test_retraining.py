"""Correction scheduling tests with controlled training boundaries and temporary data."""

import threading
import time
from concurrent.futures import ThreadPoolExecutor

import pytest

import calibration
from samples import FRAME_BYTES

CLIP = bytes(FRAME_BYTES * 5)


@pytest.fixture
def session(tmp_path, monkeypatch):
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path))
    return calibration.Calibration()


def fill(session):
    for index, phrase in enumerate(calibration.PROMPTS):
        session.save(calibration.SPEAKER, index, phrase, CLIP)


def wait_idle(session):
    deadline = time.monotonic() + 3
    while session.status()["running"]:
        assert time.monotonic() < deadline, "Training did not finish"
        time.sleep(0.005)
    return session.status()


def test_correction_waits_for_matching_calibration(session, monkeypatch):
    calls = []
    monkeypatch.setattr(calibration, "train", lambda *args: calls.append(args))
    assert session.correction_saved() == "saved"
    fill(session)
    session.save(calibration.SPEAKER, 0, "Different phrase", CLIP)
    assert session.correction_saved() == "saved"
    assert not session.status()["running"] and not calls


@pytest.mark.parametrize("manual_first", [False, True])
def test_concurrent_corrections_coalesce_without_overlapping(session, monkeypatch, manual_first):
    fill(session)
    entered = [threading.Event() for _ in range(2)]
    release = [threading.Event() for _ in range(2)]
    calls = []

    def trainer(speaker, epochs, progress):
        index = len(calls)
        calls.append((speaker, epochs))
        progress(f"Pass {index}")
        entered[index].set()
        assert release[index].wait(5)
        return {"selected": "new", "pass": index}

    monkeypatch.setattr(calibration, "train", trainer)
    try:
        if manual_first:
            session.start()
        else:
            assert session.correction_saved() == "started"
        assert entered[0].wait(3)
        with ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(lambda _: session.correction_saved(), range(30)))
        assert results == ["queued"] * 30
        assert not entered[1].is_set()
        assert session.status()["message"] == "Pass 0"
        release[0].set()
        assert entered[1].wait(3)
        assert session.status()["running"]
        with pytest.raises(RuntimeError, match="already running"):
            session.start()
        with pytest.raises(RuntimeError, match="in progress"):
            session.save(calibration.SPEAKER, 0, calibration.PROMPTS[0], CLIP)
    finally:
        for event in release:
            event.set()
    assert wait_idle(session)["result"] == {"selected": "new", "pass": 1}
    assert calls == [(calibration.SPEAKER, 4)] * 2


def test_queued_correction_survives_trainer_failure_and_resets(session, monkeypatch):
    fill(session)
    runs = []

    def trainer(speaker, epochs, progress):
        runs.append(1)
        if len(runs) == 1:
            assert session.correction_saved() == "queued"
            raise ValueError("First pass could not finish")
        return {"selected": "stock"}

    monkeypatch.setattr(calibration, "train", trainer)
    assert session.correction_saved() == "started"
    assert wait_idle(session)["message"] == "Stock model retained"
    assert len(runs) == 2
    session.start()
    assert wait_idle(session)["result"] == {"selected": "stock"}
    assert len(runs) == 3
