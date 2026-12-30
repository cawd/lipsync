import json
import tarfile

import numpy as np
import pytest

from prime import phone_extra as phone


def test_group_all_versions_and_people_before_filtering():
    rows, crc = [], {}

    def add(person, version, phrase, checksum, copies, size=10):
        for _ in range(copies):
            name = f"member-{len(rows):02}"
            rows.append(dict(member=name, speaker=person, version=version, phrase=phrase, size=size))
            crc[name] = checksum

    add(7, 7, 0, 100, 2)
    add(7, 7, 1, 101, 3)
    add(7, 7, 2, 102, 2)
    add(7, 7, 2, 103, 1)
    add(7, 1, 2, 103, 1)  # A GRID conflict invalidates the other pair for that key.
    add(7, 10, 3, 104, 2)
    add(6, 10, 3, 104, 1)
    add(7, 10, 4, 105, 2)
    add(7, 10, 5, 105, 1)
    add(7, 10, 6, 106, 2)
    add(7, 10, 6, 107, 2)
    add(7, 10, 7, 108, 2)
    add(7, 10, 7, 0, 1, size=0)
    add(7, 1, 8, 109, 2)
    add(7, 10, 9, 110, 1)
    groups = list(phone.candidates(reversed(rows), crc))
    assert [[r["member"] for r in g] for g in groups] == [
        ["member-00", "member-01"], ["member-02", "member-03", "member-04"]]


def test_fetch_requires_precise_range_and_size(monkeypatch, tmp_path):
    def fetch(payload):
        monkeypatch.setattr(phone.subprocess, "check_output", lambda _: payload)
        return phone.interval(tmp_path, 10, 13)

    for response in (b"abc200", b"ab206 bytes 10-12/3164477708", b"abc206 bytes 10-13/3164477708"):
        with pytest.raises(ValueError, match="HTTP range"):
            fetch(response)
    assert fetch(b"abc206 bytes 10-12/3164477708") == b"abc"
    (tmp_path / "part-10").write_bytes(b"ab")
    with pytest.raises(ValueError, match="Incomplete"):
        phone.interval(tmp_path, 10, 13)


def test_motion_screen_catches_mirror_brightness_and_static_video(tmp_path):
    rng = np.random.default_rng(73)
    data = rng.integers(10, 220, size=(16, 88, 88), dtype=np.uint8)
    old, new = tmp_path / "old", tmp_path / "new"
    old.mkdir()
    new.mkdir()
    (old / "a.gray").write_bytes(data.tobytes())
    inventory = {"a": {"sha256": phone.sha256(data.tobytes()).hexdigest()}}
    for candidate in (data, data[:, :, ::-1] + 10, np.zeros_like(data)):
        (new / "b.gray").write_bytes(candidate.tobytes())
        with pytest.raises(ValueError, match="duplicate|motion"):
            phone.screen(new, old, inventory)
    (new / "b.gray").write_bytes(rng.integers(0, 255, size=data.shape, dtype=np.uint8).tobytes())
    assert phone.screen(new, old, inventory)["previous"] < .85


def test_failure_denominator_and_archive_allowlist(tmp_path, monkeypatch):
    crops = tmp_path / "crops"
    crops.mkdir()
    refs = {f"liptype_p07_v07_ph{i:02}_abcde12345": f"sample {i}" for i in range(21)}
    excluded = "liptype_p06_v10_ph00_abcde12345"
    refs[excluded] = "excluded"
    for k in list(refs)[:8] + [excluded]:
        (crops / (k + ".gray")).write_bytes(k.encode())
    (crops / "source.mp4").write_bytes(b"never package")
    # These synthetic clips have a different checksum from the research release.
    with monkeypatch.context() as patch:
        patch.setattr(phone, "cohort", lambda _, **kwargs: None)
        folder = phone.freeze(tmp_path, refs, crops)
    monkeypatch.setattr(phone, "SPLIT", phone.folder_pin(folder))
    all_refs, valid = phone.cohort(folder)
    assert len(all_refs) == 21 and len(valid) == 8 and excluded not in all_refs
    with tarfile.open(tmp_path / "phone-extra.tar") as archive:
        files = {f"phone-extra/{k}.gray" for k in valid}
        files.update(f"phone-extra/{name}" for name in ("manifest.json", "valid.json", "SOURCE.txt"))
        assert set(archive.getnames()) == files
    retry = tmp_path / "recovered"
    retry.mkdir()
    for k in list(refs)[8:18]:
        (retry / (k + ".gray")).write_bytes(k.encode())
    collision = retry / (next(iter(valid)) + ".gray")
    collision.write_bytes(b"replacement")
    with pytest.raises(ValueError, match="without replacing"):
        phone.freeze(tmp_path, refs, crops, retry)
    collision.unlink()
    with monkeypatch.context() as patch:
        patch.setattr(phone, "cohort", lambda _, **kwargs: None)
        edge = phone.freeze(tmp_path, refs, crops, retry)
    monkeypatch.setattr(phone, "EDGE_SPLIT", phone.folder_pin(edge))
    edge_refs, edge_valid = phone.cohort(edge, edge=True)
    assert edge_refs == all_refs and valid < edge_valid and len(edge_valid) == 18
    for k in valid:
        assert (folder / (k + ".gray")).read_bytes() == (edge / (k + ".gray")).read_bytes()
    with pytest.raises(ValueError, match="denominator"):
        phone.cohort(edge)
    # Crops, references and tracking failures all participate in the digest.
    selected = folder / "valid.json"
    for path in (next(folder.glob("*.gray")), selected, folder / "manifest.json"):
        saved = path.read_bytes()
        path.write_bytes(json.dumps([]).encode())
        with pytest.raises(ValueError, match="denominator"):
            phone.cohort(folder)
        path.write_bytes(saved)
    (folder / "manifest.json").write_bytes(selected.read_bytes())
    with pytest.raises(ValueError, match="denominator"):
        phone.cohort(folder)


def test_edge_experiment_uses_only_the_pinned_temporary_guard(tmp_path, monkeypatch):
    original = "center.x + radius < CGFloat(width - 1), center.y + radius < CGFloat(height - 1),"
    expected = """center.x + radius < CGFloat(width - 1), center.y + 0.75 * radius < CGFloat(height - 1),
              current.contour.visionPoints.allSatisfy({ $0.y >= 5 }),"""
    path = tmp_path / "LipSyncApp/Capture/MouthCropper.swift"
    path.parent.mkdir(parents=True)
    path.write_text(original)
    monkeypatch.setattr(phone, "ROOT", tmp_path)
    monkeypatch.setattr(phone, "EDGE_SOURCE", phone.sha256(expected.encode()).hexdigest())
    source = phone.edge_source()
    assert source == expected and path.read_text() == original
    path.write_text(original + "changed")
    with pytest.raises(ValueError, match="temporary cropper"):
        phone.edge_source()
