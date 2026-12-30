import json
from pathlib import Path
from types import SimpleNamespace

import pytest

from prime import replay_tuned as replay


def test_isolated_blind_replay(tmp_path, monkeypatch):
    data = tmp_path / "test"
    data.mkdir()
    (data / "manifest.json").write_text(json.dumps([
        {"id": "ignored", "reference": "ignored"},
        {"id": "speaker", "reference": "hello world"},
        {"id": "ignored2", "reference": "ignored"},
    ]))
    frames = bytes(5 * 88 * 88)
    (data / "speaker.gray").write_bytes(frames)
    app = tmp_path / "stage/LipSync.app"
    original = app / "Contents/Resources/MacReader.safetensors"
    original.parent.mkdir(parents=True)
    original.write_bytes(b"original")
    new = tmp_path / "trial.safetensors"
    new.write_bytes(b"updated")
    monkeypatch.setattr(replay, "APP", app)
    monkeypatch.setenv("LIPSYNC_STUDY_PROJECTION", "private")
    monkeypatch.setenv("LIPSYNC_POLICIES", "other")
    signed = []

    def run(command, **options):
        if command[0] == "/usr/bin/codesign":
            trial = command[-1]
            assert trial != app
            reader = trial / "Contents/Resources/MacReader.safetensors"
            assert reader.read_bytes() == b"updated"
            assert not reader.samefile(new) and not reader.samefile(original)
            signed.append(trial)
            return
        assert command == [signed[0] / "Contents/MacOS/LipSync", "--study-reader"]
        env = options["env"]
        assert "LIPSYNC_STUDY_PROJECTION" not in env and "LIPSYNC_POLICIES" not in env
        inputs = Path(env["LIPSYNC_BENCHMARK"])
        assert json.loads((inputs / "manifest.json").read_bytes()) == [{"id":"0", "reference":"hidden"}]
        assert (inputs / "0.gray").read_bytes() == frames
        return SimpleNamespace(stdout='["0","Hello world!","hello word"]\noriginal missing 0 empty 0\n')

    monkeypatch.setattr(replay.subprocess, "run", run)
    result = replay.replay(new, data, offset=1, limit=1)
    assert result["clips"] == 1 and result["words"] == 2
    assert result["raw"] == dict(errors=1, exact=0, wer=0.5)
    assert result["clean"] == dict(errors=0, exact=1, wer=0)
    assert not signed[0].exists() and original.read_bytes() == b"original"


@pytest.mark.parametrize("output", ['["1","yes"]\nmissing 0 empty 1', '["0",""]\n missing 1 empty 0'])
def test_incomplete_results_fail(monkeypatch, tmp_path, output):
    monkeypatch.setattr(replay.subprocess, "run", lambda *a, **kw: SimpleNamespace(stdout=output))
    with pytest.raises(ValueError, match="Incomplete"):
        replay.decode("ignored", tmp_path, 1)


def test_invalid_file_id(tmp_path):
    (tmp_path / "manifest.json").write_text('[{"id":"../file","reference":"hi"}]')
    with pytest.raises(ValueError, match="Invalid"):
        replay.prepare(tmp_path, tmp_path / "out", 0, None)


def test_empty_beams_are_counted_as_deletions():
    result = replay.score(["hello there"], [["0", ""]])
    assert result["raw"] == result["clean"] == dict(errors=2, exact=0, wer=1)
