from hashlib import sha256

import numpy as np
import pytest

from prime import timing_audit as audit


def test_motion_window_gain_and_direction():
    video = np.full((21, 88, 88), 20, dtype=np.uint8)
    video[:5, 28:60, 26:62] += 50
    early = audit.motion(video)
    assert early["edge"] == early["start"] == 4
    assert early["end"] == 0
    assert early["centroid_offset_ms"] == pytest.approx(-220)
    late = audit.motion(video[::-1])
    assert late["edge"] == late["end"] == 4
    assert late["centroid_offset_ms"] == pytest.approx(220)
    brighter = audit.motion(3 * video + 4)
    assert brighter["lip_activity"] == pytest.approx(3 * early["lip_activity"])
    assert brighter["relative_activity"] == pytest.approx(early["relative_activity"])
    assert brighter["edge"] == early["edge"]
    assert early["moving_width_px"] == pytest.approx(.8 * 36)
    assert early["side_shift_px"] == 0


def test_estimated_residual_translation_rejects_additive_flicker():
    y, x = np.indices((88, 88))
    texture = (110 + 40 * np.sin(x / 3) + 40 * np.cos(y / 4)).astype(np.uint8)
    for axis in (0, 1):
        moving = np.stack([texture, np.roll(texture, shift=1, axis=axis) + 5])
        assert audit.side_translation(moving) == pytest.approx(1, abs=.06)
    assert audit.side_translation(np.stack([texture, texture + 5])) == 0


def test_camera_brightness_change_is_discounted():
    video = np.full((21, 88, 88), 80, dtype=np.uint8)
    video[:4] += 40
    result = audit.motion(video)
    assert result["side_activity"] > 0
    assert result["lip_activity"] == result["edge"] == result["relative_activity"] == 0
    assert result["moving_width_px"] == result["side_shift_px"] == 0
    video[7:11, 28:60, 26:62] += 50
    result = audit.motion(video)
    assert result["lip_activity"] > 0 and result["edge"] == 0
    with pytest.raises(ValueError, match="Incomplete"):
        audit.motion(video[:5])


def test_public_record_and_original_video_clock_must_match(tmp_path):
    record = tmp_path / "record"
    record.write_bytes(b"expected")
    digest = sha256(b"expected").hexdigest()
    assert audit.checked(record, digest) == b"expected"
    record.write_bytes(b"altered")
    with pytest.raises(ValueError, match="changed"):
        audit.checked(record, digest)

    def receipt(n):
        count = len(audit.crop.timeline(np.arange(n) / 30))
        tracking = dict(frames=count, source_frames=n, probes=13, detections=13)
        return dict(frames=count, source_frames=n, tracking=tracking)

    pick = [7, 6, 1001, 2001, "unused"]
    result = audit.clock("train_00007", pick, receipt(30))
    assert result["start_ms"] == pytest.approx(1000 / 30 - 1)
    assert result["end_ms"] == pytest.approx(1)
    assert result["clipped"] == 0
    with pytest.raises(ValueError, match="source span"):
        audit.clock("train_00007", pick, receipt(29))
    assert audit.clock("train_00049", [49, *pick[1:]], receipt(29))["clipped"] == 1
    with pytest.raises(ValueError, match="Resampling"):
        audit.clock("train_00007", pick, dict(receipt(30), frames=24))


def test_adjustment_matches_direct_weighted_fit_and_is_reproducible():
    rng = np.random.default_rng(60)
    sessions = np.repeat(np.arange(5), 16)
    words = np.tile([5, 7, 8, 10], 20)
    duration = words / 2 + rng.random(len(words))
    motion = rng.normal(size=len(words))
    errors = np.stack([rng.binomial(words, .5), rng.binomial(words, .2)], axis=1)
    inputs = motion, errors, sessions, words, duration
    measured = audit.association(*inputs, draws=100)
    assert audit.association(*inputs, draws=100) == measured
    # Independent calculation with explicit session and word-count indicators.
    x = np.column_stack([np.eye(5)[sessions], words == 7, words == 8, words == 10,
                         np.log(duration), (motion - motion.mean()) / motion.std()])
    w = np.sqrt(words[:, None])
    y = errors / words[:, None]
    beta = np.linalg.lstsq(w * x, w * y, rcond=None)[0]
    reduced = np.linalg.lstsq(w * x[:, :-1], w * y, rcond=None)[0]
    rss = ((w * (y - x @ beta))**2).sum(axis=0)
    null = ((w * (y - x[:, :-1] @ reduced))**2).sum(axis=0)
    for i, result in enumerate(measured):
        assert result["adjusted_pp_per_sd"] == pytest.approx(100 * beta[-1, i])
        assert result["partial_r2"] == pytest.approx(1 - rss[i] / null[i])


def test_prediction_evaluates_other_sessions():
    sessions = np.repeat([1, 2, 3, 4], 12)
    motion = np.tile([0, 1, 2, 3], 12)
    words = np.full(len(sessions), 6)
    errors = np.column_stack((motion, np.where(sessions <= 2, motion, 3 - motion)))
    same, reversed_effect = audit.association(motion, errors, sessions, words, words, draws=100)
    assert same["loso_squared_error_gain"] == pytest.approx(1)
    assert reversed_effect["loso_squared_error_gain"] < 0


def test_incremental_comparison_uses_the_same_held_sessions():
    sessions = np.repeat([1, 2, 3, 4], 12)
    motion = np.tile([0, 1, 2, 3], 12)
    width = np.tile(np.repeat([-1, 0, 1], 4), 4)
    words = np.full(len(sessions), 8)
    y = ((2 + motion + width) / words)[:, None]
    inputs = y, sessions, words
    # The new feature fills in all the residual error. A duplicate cannot.
    assert audit.held_session_gain([width], *inputs, baseline=[motion])[0] == pytest.approx(1)
    assert audit.held_session_gain([motion], *inputs, baseline=[motion])[0] == pytest.approx(0)
