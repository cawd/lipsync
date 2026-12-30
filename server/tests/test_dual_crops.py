from hashlib import sha256
import importlib.util
import json
from pathlib import Path

import pytest


path = Path(__file__).resolve().parents[2] / "scripts/dual_crops.py"
spec = importlib.util.spec_from_file_location("dual_crops", path)
dual = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dual)


def test_no_unselected_session_or_reference_in_timing_input(tmp_path):
    ids = dual.IDS[:50]
    refs = {k: f"sample {i}" for i, k in enumerate(ids)}
    lengths = dict.fromkeys(ids, 25)
    labels = {k: dict(start=i, end=i+1, transcript=refs[k]) for i, k in enumerate(ids)}
    data = dual.cues(2, labels, refs, lengths)
    assert all(set(cue) == {"id", "frames", "start", "end"} for cue in data)
    for number in (1, 4, 17, 18, 19, 20):
        with pytest.raises(ValueError):
            dual.session(tmp_path, number)
        with pytest.raises(ValueError):
            dual.cues(number, labels, refs, lengths)
    labels[ids[1]]["start"] = .5
    with pytest.raises(ValueError, match="timing"):
        dual.cues(2, labels, refs, lengths)
    labels[ids[1]].update(start=1, transcript="different")
    with pytest.raises(ValueError, match="text"):
        dual.cues(2, labels, refs, lengths)


def test_paired_digest_and_failures(tmp_path, monkeypatch):
    monkeypatch.setattr(dual, "IDS", ("a", "b"))
    words = "sample " * 1477
    rows = [dict(id="a", reference=words), dict(id="b", reference="absent", missing=True)]
    (tmp_path / "manifest.json").write_text(json.dumps(rows))
    (tmp_path / "SOURCE.txt").write_text(dual.CREDIT)
    mouth = b"m" * 7744 * 5
    face = b"f" * 7744 * 5
    (tmp_path / "a.gray").write_bytes(mouth)
    (tmp_path / "a.face").write_bytes(face)
    digest = sha256(b"".join(sha256(data).digest()
                             for data in (mouth, face, words.encode(), b"", b"", b"absent"))).hexdigest()
    info = dual.verify(tmp_path, digest)
    assert (info["clips"], info["words"], info["missing"], info["frames"]) == (2, 1478, 1, 5)
    for replacement in (face[:-7744], mouth, face[::-1] + b"x", b"x" * len(face)):
        (tmp_path / "a.face").write_bytes(replacement)
        with pytest.raises(ValueError):
            dual.verify(tmp_path, digest)
    (tmp_path / "a.face").write_bytes(face)
    (tmp_path / "b.gray").touch()
    with pytest.raises(ValueError, match="Unexpected public files"):
        dual.verify(tmp_path, digest)
    (tmp_path / "b.gray").unlink()
    (tmp_path / "manifest.json").write_text(json.dumps(rows[:1]))
    with pytest.raises(ValueError, match="ordering"):
        dual.verify(tmp_path, digest)
