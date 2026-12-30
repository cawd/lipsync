from hashlib import sha256
import io
import json
import struct
from types import SimpleNamespace
import zlib

import numpy as np
import pytest

from prime import conversation_face as face


def test_request_excludes_adjacent_transcript_and_rejects_corruption(tmp_path, monkeypatch):
    filename = b"SoniSpeech_silent_eval/session_017/video.mp4"
    movie = b"video-only"
    header = bytearray(58 + len(filename))
    header[:4] = b"PK\x03\x04"
    struct.pack_into("<IIIHH", header, 14, zlib.crc32(movie), len(movie), len(movie), len(filename), 28)
    header[30:30 + len(filename)] = filename
    source = dict(uid="archive", total=500, offset=23, length=len(movie), crc32=zlib.crc32(movie),
                  name="silent_eval_017", sha256=sha256(movie).hexdigest())
    calls = []

    def reply(uid, total, start, length):
        calls.append((uid, total, start, length))
        return io.BytesIO((header + movie + b"excluded")[:length])

    monkeypatch.setattr(face.pack, "response", reply)
    path = face.movie(source, tmp_path, None)
    assert path.read_bytes() == movie
    assert calls == [("archive", 500, 23, len(header) + len(movie))]
    path.unlink()
    with pytest.raises(ValueError, match="hash mismatch"):
        face.movie(dict(source, sha256="0" * 64), tmp_path, None)


def test_five_hz_interpolation_is_centered_and_rejects_uncertain_tracks():
    boxes = {i: np.array([200. + i, 200., 140.]) for i in (0, 5, 10, 15, 20)}
    values = face.smooth(boxes, 21)
    assert values.shape == (21, 3)
    assert np.allclose(values[4:-4, 0], np.arange(204., 217.))
    assert np.allclose(values[:, 2], 140.)
    # A single missing probe can be bridged, never an indefinitely stale track.
    boxes.pop(10)
    assert np.allclose(values, face.smooth(boxes, 21))
    boxes.pop(5)
    with pytest.raises(face.crop.TrackingError, match="gap"):
        face.smooth(boxes, 21)
    boxes[5] = np.array([460., 200., 140.])
    with pytest.raises(face.crop.TrackingError, match="unstable"):
        face.smooth(boxes, 21)


def test_support_leading_gap_is_repeated_and_other_takes_unchanged(monkeypatch):
    frames = [SimpleNamespace(width=1920, height=1080, format=SimpleNamespace(name="yuv420p"),
                              rotation=0, value=i) for i in range(15)]
    times = np.arange(15) / 30
    count = len(face.crop.timeline(times))
    grid = np.indices((88, 88)).sum(axis=0).astype(np.uint8)
    worker = SimpleNamespace(cv=None)
    monkeypatch.setattr(face, "face_box", lambda *_: np.array([130., 125., 150.]))
    monkeypatch.setattr(face, "render", lambda cv, f, box: grid + f.value)
    original = face.face_clip(worker, "train_00001", frames, times, count)
    support = face.face_clip(worker, face.REPEAT_FIRST, frames, times, count)
    assert original[:7744] != original[7744:15488]
    assert support[:7744] == support[7744:15488]
    assert support[7744:] == original[7744:]
    with pytest.raises(ValueError, match="timing"):
        face.face_clip(worker, "train_00001", frames, times, count + 1)
    monkeypatch.setattr(face, "face_box", lambda *_: None)
    with pytest.raises(face.crop.TrackingError, match="coverage"):
        face.face_clip(worker, "train_00001", frames, times, count)


def test_sidecar_preserves_order_missing_rows_and_no_text(tmp_path):
    keys = ["train_00123", "test_00999"]
    pixels = bytes(range(88)) * (88 * 5)
    digest = sha256(pixels).hexdigest()
    plan = dict(order=keys, sources=[dict(name="session", items=[[k, 0, 200, 5, "mouth"] for k in keys])])
    cache = tmp_path / "cache/session"
    cache.mkdir(parents=True)
    (cache / (keys[0] + ".face")).write_bytes(pixels)
    records = [dict(id=keys[0], frames=5, sha256=digest), dict(id=keys[1], frames=0, sha256=None, failure="gap")]
    (cache / "report.json").write_bytes(face.encode(dict(plan=face.PLAN, rows=records)))
    folder = tmp_path / "faces"
    summary = face.publish(cache.parent, folder, plan)
    assert summary["clips"] == 2 and summary["tracked"] == summary["missing"] == 1
    assert summary["frames"] == 5
    index = folder / "index.json"
    assert json.loads(index.read_bytes()) == [records[0], dict(id=keys[1], frames=0, sha256=None)]
    assert summary == face.validate(folder, plan, summary["faces_sha256"])
    extra = folder / (keys[1] + ".face")
    extra.write_bytes(pixels)
    with pytest.raises(ValueError, match="Extra"):
        face.validate(folder, plan, summary["faces_sha256"])
    extra.unlink()
    records[1] = dict(id=keys[1], frames=0, sha256=None, reference="must not be present")
    index.write_bytes(face.encode(records))
    with pytest.raises(ValueError, match="fields"):
        face.validate(folder, plan, sha256(index.read_bytes()).hexdigest())
