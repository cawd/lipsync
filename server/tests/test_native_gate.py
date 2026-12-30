"""Validate candidate selection without accessing a user's clips or Mac."""
import json
from types import SimpleNamespace

import pytest

import native_gate as gate
from samples import FRAME_BYTES
from train import selection_report


def test_native_test_only_receives_blinded_clips(tmp_path, monkeypatch):
    monkeypatch.setattr(gate, 'write_projection', lambda adapter, path: path)
    responses = iter(["", "the red hat", "the hat"])
    paths = []

    def replay(command, *, env, **kwargs):
        from pathlib import Path
        folder = Path(env["LIPSYNC_BENCHMARK"])
        paths.append(folder)
        assert "LIPSYNC_DATA" not in env
        assert all(r["reference"]=="hidden" for r in json.loads((folder/"manifest.json").read_text()))
        assert len(list(folder.glob("*.gray")))==6
        reading = next(responses)
        lines = [json.dumps([str(i), "ignore cleanup", reading]) for i in range(6)]
        return SimpleNamespace(stdout="\n".join(lines)+"\noriginal raw missing 0 empty 0")
    monkeypatch.setattr(gate.subprocess, "run", replay)
    dummy = SimpleNamespace(state_dict=lambda: {})
    samples = [("the red hat", bytes([i])*5*FRAME_BYTES) for i in range(6)]
    scores = gate.compare(samples, "base", dummy, dummy)
    assert scores == {"stock":18, "previous":0, "candidate":6}
    assert all(not p.exists() for p in paths)


def test_truncated_output_aborts_instead_of_installing(tmp_path, monkeypatch):
    monkeypatch.setattr(gate.subprocess, "run", lambda *args, **kwargs:
                        SimpleNamespace(stdout='["0", "hello", "hello"]\nmissing 0 empty 0'))
    with pytest.raises(ValueError, match='Incomplete'):
        gate.predictions(tmp_path, tmp_path / "weights", 6)


@pytest.mark.parametrize("candidate,prior,selection", [
    (1, True, "new"), (2, True, "previous"), (4, True, "previous"),
    (5, False, "stock"), (4, False, "new"),
])
def test_native_gate_on_a_training_time_winner(candidate,prior,selection):
    scores = dict(stock=5,previous=2 if prior else 5,candidate=candidate)
    report = selection_report(38,6,3 if prior else 6,1,prior,scores)
    assert report["selected"] == selection
    assert report["active"] == min(scores.values())
    assert report["candidate"] == candidate
    assert report["training"]["candidate"] == 1


def test_training_only_gate_still_requires_strict_win():
    assert selection_report(10,3,1,1,True,None) == dict(
        words=10,stock=3,candidate=1,active=1,selected="previous")
    assert selection_report(10,3,3,3,False,None)["selected"] == "stock"
