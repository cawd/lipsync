from hashlib import sha256
import json
from pathlib import Path
import sys

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from scripts import tal_pairs as pairs


def prompt(cache, path, text):
    p = cache / path
    p.parent.mkdir(exist_ok=True, parents=True)
    p.write_text(text + "\n2020-01-01")


def test_join_by_session_and_label_across_numbering(tmp_path):
    prompt(tmp_path, "TaL1/day1_no_vid_sync/009_xaud.txt", "Hello again!")
    prompt(tmp_path, "TaL1/day2/044_aud.txt", "Hello again!")
    prompt(tmp_path, "TaL80/01fi/062_aud.txt", "Hello again!")
    prompt(tmp_path, "TaL80/05ms/062_aud.txt", "Held out")
    rows = [dict(id=key, reference="HELLO, again") for key in [
        "TaL1_day1_no_vid_sync_006_xsil", "TaL1_day2_010_sil", "TaL1_day3_009_sil", "TaL80_01fi_057_sil"]]
    matched, skipped = pairs.match(tmp_path, ["TaL1", "01fi"], rows)
    assert [p.stem for _, _, p in matched] == ["009_xaud", "044_aud", "062_aud"]
    assert [r["id"] for r in skipped] == [rows[2]["id"]]
    with pytest.raises(ValueError, match="speaker"):
        pairs.match(tmp_path, ["TaL1", "01fi"], [dict(id="TaL80_05ms_010_sil", reference="Held out")])


def test_refuse_duplicate_target_or_ambiguous_session(tmp_path):
    row = dict(id="TaL1_day1_no_vid_sync_001_sil", reference="One")
    prompt(tmp_path, "TaL1/day1_no_vid_sync/095_aud.txt", "One")
    with pytest.raises(ValueError, match="repeated"):
        pairs.match(tmp_path, ["TaL1"], [row, row])
    prompt(tmp_path, "TaL1/day1_no_vid_sync/097_xaud.txt", "One")
    with pytest.raises(ValueError, match="Ambiguous"):
        pairs.match(tmp_path, ["TaL1"], [row])


def test_alignment_and_digest_filters():
    row = dict(reference="A B", frames=10)
    pixels = bytes([123]) * 7744 * 8
    seen = set()
    assert pairs.verify(row, "AB", pixels, str.split, seen) == "Token mismatch"
    assert pairs.verify(row, "A B", pixels[:-1], str.split, seen) == "Invalid voiced duration"
    assert pairs.verify(row, "A B", pixels, lambda s: [4]*5, seen) == "Impossible CTC alignment"
    assert not seen
    assert pairs.verify(row, "A B", pixels, str.split, seen) is None
    assert seen == {sha256(pixels).hexdigest()}
    assert pairs.verify(row, "A B", pixels, str.split, seen) == "Duplicate pixels"


def test_missing_shared_metadata_only_for_tal1(monkeypatch, tmp_path):
    monkeypatch.setattr(pairs.aux, "folders", lambda u: {"TaL80": ["01fi"], "TaL1": ["day2"]})
    class Fake:
        st_size = 50
        def stat(self):
            return self
    def files(folder, pattern):
        if pattern == "*_xaud.txt":
            return [Fake()]*48 if commands else []
        return [Fake()]*(8859 if folder.name == "01fi" else 1198)
    commands = []
    monkeypatch.setattr(Path, "glob", files)
    monkeypatch.setattr(pairs.subprocess, "run", lambda args, **kw: commands.append(args))
    pairs.metadata(tmp_path, ["TaL1","01fi"], False)
    assert len(commands) == 1 and "--include=*_xaud.txt" in commands[0]
    assert commands[0][-2].endswith("/TaL1/core/")
