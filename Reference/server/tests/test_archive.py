import json
from pathlib import Path

import pytest

from archive import copy_set, read_set, verified
from samples import FRAME_BYTES, load_samples, save_sample, speaker_dir


def test_restore_is_exact_and_never_overwrites(tmp_path, monkeypatch):
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path / "original"))
    prompts = json.loads((Path(__file__).parents[1] / "prompts.json").read_text())
    for i, prompt in enumerate(prompts):
        save_sample("parker", i, prompt, bytes([i]) * FRAME_BYTES * 5)
    original = load_samples("parker")
    backup = tmp_path / "backup"
    copy_set(read_set(speaker_dir("parker")), backup, backup=True)
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path / "new"))
    target = speaker_dir("parker")
    copy_set(verified(backup), target)
    assert load_samples("parker") == original
    assert target.stat().st_mode & 0o077 == 0
    assert (target / "00.clip").stat().st_mode & 0o077 == 0
    with pytest.raises(FileExistsError):
        copy_set(verified(backup), target)
    file = backup / "parker/00.clip"
    file.write_bytes(file.read_bytes()[:-1] + b"X")
    with pytest.raises(ValueError, match="checksum"):
        verified(backup)
    assert load_samples("parker") == original
