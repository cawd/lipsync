from hashlib import sha256
import io
import json
import tarfile

import pytest

from prime import rest_hold as rest


def test_only_pinned_development_manifest_is_accepted(tmp_path, monkeypatch):
    path = tmp_path / "public.tar"
    raw = json.dumps([{"id": f"TaL80_{i%12+1:02}fe_021_sil"} for i in range(97)]).encode()
    with tarfile.open(path, "w") as archive:
        for name, data in (("test/manifest.json", b"unreadable"), ("dev/manifest.json", raw)):
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            archive.addfile(entry, io.BytesIO(data))
    with pytest.raises(ValueError, match="Changed dev"):
        rest.development(path)
    monkeypatch.setattr(rest, "DEV", sha256(raw).hexdigest())
    assert len(set(rest.development(path))) == 12
    with pytest.raises(ValueError, match="Changed test"):
        rest.cohort(path, "test")


@pytest.mark.parametrize("offset", [11, 12])
def test_held_speakers_must_be_disjoint_even_when_pinned(tmp_path, monkeypatch, offset):
    path = tmp_path / "public.tar"
    with tarfile.open(path, "w") as archive:
        for split, count, start in (("dev", 97, 1), ("test", 101, offset+1)):
            raw = json.dumps([{"id": f"TaL80_{i%12+start:02}fe_021_sil"} for i in range(count)]).encode()
            entry = tarfile.TarInfo(f"{split}/manifest.json")
            entry.size = len(raw)
            archive.addfile(entry, io.BytesIO(raw))
            monkeypatch.setattr(rest, split.upper(), sha256(raw).hexdigest())
    if offset == 11:
        with pytest.raises(ValueError, match="Overlapping"):
            rest.cohort(path, "test")
    else:
        assert set(rest.cohort(path, "test")).isdisjoint(rest.development(path))
        with pytest.raises(ValueError, match="Invalid split"):
            rest.cohort(path, "train")


def test_source_task_hash_and_link_validated_before_decode(tmp_path, monkeypatch):
    speaker = tmp_path / "01fe"
    speaker.mkdir()
    prompt = speaker / "001_swa.txt"
    video = speaker / "001_swa.mp4"
    prompt.write_bytes(b"[swallow]\r\n")
    video.write_bytes(b"fixture")
    monkeypatch.setattr(rest, "ORIGINAL", sha256(prompt.read_bytes() + video.read_bytes()).hexdigest())
    assert rest.sources(tmp_path, ["01fe"]) == [video]
    video.write_bytes(b"modified")
    with pytest.raises(ValueError, match="Changed public"):
        rest.sources(tmp_path, ["01fe"])
    video.unlink()
    video.symlink_to(prompt)
    with pytest.raises(ValueError, match="linked"):
        rest.sources(tmp_path, ["01fe"])
    prompt.write_bytes(b"speech")
    with pytest.raises(ValueError, match="Wrong task"):
        rest.sources(tmp_path, ["01fe"])


def test_grid_uses_nearest_pts_ties_earlier_and_omits_endpoint():
    pts = list(range(0, 201, 2))
    # 75 ticks/s, one 25 Hz frame every 3 ticks.
    target = rest.sampled_pts(pts, 75, 67)
    assert target[:5] == [0, 2, 6, 8, 12]
    assert target[-1] == 198
    assert rest.sampled_pts(pts, 100, 50) == list(range(0, 200, 4))
    with pytest.raises(ValueError, match="timestamps"):
        rest.sampled_pts(pts[:10] + pts[11:], 75, 67)
    with pytest.raises(ValueError, match="duration"):
        rest.sampled_pts(pts, 100, 51)


def test_edges_are_fixed_before_review_and_keep_open_and_uncertain():
    raw = b"".join(bytes([i]) * rest.FRAME for i in range(64))
    all_rows = [row for i in range(1, 13) for row in rest.windows(f"take_{i:02}", raw)]
    assert [sum(r[0] == group for r in all_rows) for group in ("full", "edges", "closed")] == [12, 24, 20]
    for group, name, start, stop, data in all_rows:
        assert data == raw[rest.FRAME*start:rest.FRAME*stop]
        if group == "closed":
            assert name[:7] not in rest.REVIEW
        if group != "full":
            assert (start, stop) == ((0, 25) if name.endswith("_first") else (39, 64))
    for bad in (raw[:49*rest.FRAME], raw[:-1]):
        with pytest.raises(ValueError, match="Bad full take"):
            list(rest.windows("take_01", bad))


def test_test_edges_are_individually_reviewed_and_keep_numbering_exception():
    # Identical synthetic pixels have no influence on control eligibility.
    raw = bytes(64 * rest.FRAME)
    rows = [r for i in range(1, 13) for r in rest.windows(f"take_{i:02}", raw, "test")]
    assert [sum(r[0] == group for r in rows) for group in ("full", "edges", "closed")] == [12, 24, 18]
    closed = {r[1] for r in rows if r[0] == "closed"}
    assert len({key[:7] for key in closed}) == 10
    assert "take_05_last" in closed and "take_05_first" not in closed
    assert "take_06" in {r[1] for r in rows if r[0] == "full"}
    assert not any(k.startswith("take_06") for k in closed)
    assert [(split, i) for split in ("dev", "test") for i in range(1, 13)
            if rest.source_stem(split, i) != "001_swa"] == [("test", 6)]
    assert rest.source_stem("test", 6) == "002_swa"


def test_replay_requires_exact_output_set_and_hash(tmp_path, monkeypatch):
    data = bytes(rest.FRAME)
    index = []
    for group in ("full", "edges", "closed"):
        folder = tmp_path / group
        folder.mkdir()
        (folder / "id.gray").write_bytes(data)
        index.append(dict(group=group, id="id", from_frame=0, to_frame=1, sha256=sha256(data).hexdigest()))
    raw = json.dumps(dict(clips=index)).encode()
    (tmp_path / "index.json").write_bytes(raw)
    (tmp_path / "SOURCE.txt").write_text(rest.SOURCE)
    monkeypatch.setattr(rest, "INDEX", sha256(raw).hexdigest())
    assert sum(rest.verify(tmp_path).values()) == 3
    with pytest.raises(ValueError, match="Changed replay index"):
        rest.verify(tmp_path, split="test")
    monkeypatch.setattr(rest, "TEST_INDEX", sha256(raw).hexdigest())
    with pytest.raises(ValueError, match="notice"):
        rest.verify(tmp_path, split="test")
    (tmp_path / "SOURCE.txt").write_text(rest.TEST_SOURCE)
    assert sum(rest.verify(tmp_path, split="test").values()) == 3
    (tmp_path / "SOURCE.txt").write_text(rest.SOURCE)
    extra = tmp_path / "full/extra.gray"
    extra.write_bytes(data)
    with pytest.raises(ValueError, match="Unexpected replay"):
        rest.verify(tmp_path)
    extra.unlink()
    (tmp_path / "closed/id.gray").write_bytes(bytes([1]) * rest.FRAME)
    with pytest.raises(ValueError, match="Changed replay bytes"):
        rest.verify(tmp_path)
