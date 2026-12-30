from hashlib import sha256
import json

import numpy as np
import pytest

from prime import conversation_crop as crop


def marks(shift=0j, scale=1+0j):
    ref = crop.REFERENCE
    return np.r_[scale * ref + shift, scale * ref[4:].mean() + shift, scale * ref.mean() + shift]


def test_fixed_asset_checked_before_import_or_loading(tmp_path, monkeypatch):
    data = b"small synthetic fixture"
    monkeypatch.setattr(crop, "TASK_SIZE", len(data))
    monkeypatch.setattr(crop, "TASK_SHA", sha256(data).hexdigest())
    path = tmp_path / "face.task"
    monkeypatch.setattr(crop.subprocess, "check_output", lambda cmd: b"x" * len(data))
    with pytest.raises(ValueError, match="SHA-256"):
        crop.fetch_task(path)
    assert not path.exists()
    monkeypatch.setattr(crop.subprocess, "check_output", lambda cmd: data)
    assert crop.fetch_task(path) == path and path.read_bytes() == data
    link = tmp_path / "link.task"
    link.symlink_to(path)
    with pytest.raises(ValueError):
        crop.fetch_task(link)
    path.write_bytes(b"z" * len(data))
    with pytest.raises(ValueError, match="SHA-256"):
        crop.Cropper(path)


def test_30hz_half_slot_ties_and_dropped_frames():
    expected = crop.timeline(np.arange(70) / 30)
    assert len(expected) == 59 and expected[-1] == 69
    assert np.array_equal(crop.timeline(123456. + np.arange(70)/30), expected)
    assert len(crop.timeline(np.arange(375)/25)) == 375
    for invalid in ([], np.arange(4)/25, np.arange(376)/25, [0, .04, .08, .16, .20],
                    [0, .04, .04, .08, .12], [0, .04, .08, .12, np.nan]):
        with pytest.raises(crop.TrackingError):
            crop.timeline(invalid)


def test_six_corner_fit_preserves_linear_head_motion_and_maps_reference_grid():
    indices = [0, 2, 4, 6, 8]
    factor = 1.2 + .08j
    anchors = [marks(shift=i * (2-1j), scale=factor) for i in indices]
    centers, scales = crop.transforms(indices, anchors, 9)
    assert np.allclose(scales, factor)
    assert np.allclose(centers, crop.REFERENCE[4:].mean() * factor + np.arange(9) * (2-1j))
    matrices = crop.matrices(centers, scales, 512, 384)
    xy = matrices @ [43.5, 43.5, 1]
    assert np.allclose(xy[:, 0] + 1j * xy[:, 1], centers)
    offset = matrices @ [44.5, 43.5, 1] - xy
    assert np.allclose(offset[:, 0] + 1j * offset[:, 1], factor)
    with pytest.raises(crop.TrackingError, match="bounds"):
        crop.matrices(centers, scales, 100, 100)


def test_tracking_gaps_wrong_person_and_nonfinite_landmarks_fail_closed():
    with pytest.raises(crop.TrackingError, match="tracking_gap"):
        crop.transforms([0, 6, 8], [marks()] * 3, 9)
    with pytest.raises(crop.TrackingError, match="unstable"):
        crop.transforms([0, 2, 4], [marks(), marks(80), marks()], 5)
    for bad in (marks(scale=.1), marks(shift=np.nan)):
        with pytest.raises(crop.TrackingError, match="landmarks"):
            crop.transforms([0, 2, 4], [marks(), bad, marks()], 5)


def test_clip_reuses_only_geometry_and_resets_report(monkeypatch):
    # Exercise the full public API without fetching or invoking a detector.
    worker = object.__new__(crop.Cropper)
    frames = np.stack([np.full((256, 256, 3), i, np.uint8) for i in range(12)])
    times = np.arange(len(frames)) / 30 + 200
    events = []

    def detect(image, width, height):
        events.append(int(image[0, 0, 0]))
        return marks()

    monkeypatch.setattr(worker, "_anchor", detect)
    grid = np.indices((88, 88)).sum(axis=0).astype(np.uint8)
    monkeypatch.setattr(worker, "_render", lambda image, matrix: grid + image[0, 0, 0])
    pixels = np.frombuffer(worker.crop(frames, times), np.uint8).reshape(-1, 88, 88)
    assert np.array_equal(pixels[:, 0, 0], crop.timeline(times))
    assert len(events) < len(pixels)
    assert worker.last_report["detections"] == len(events)
    json.dumps(worker.last_report, allow_nan=False)
    monkeypatch.setattr(worker, "_anchor", lambda *args: None)
    with pytest.raises(crop.TrackingError, match="low_coverage"):
        worker.crop(frames, times)
    assert "motion" not in worker.last_report and worker.last_report["failure"] == "low_coverage"
    with pytest.raises(crop.TrackingError, match="static"):
        crop.quality(np.stack([grid] * 5))


def test_limited_luma_expansion():
    assert crop.FULL_RANGE[[0, 16, 235, 255]].tolist() == [0, 0, 255, 255]
    assert np.all(np.diff(crop.FULL_RANGE.astype(float)) >= 0)
