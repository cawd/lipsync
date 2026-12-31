"""Synthetic checks. From server run python -B -m pytest prime/quiet_motion_test.py."""
from hashlib import sha256
import json

import numpy as np
import pytest

from prime import quiet_motion as quiet


def mouth(count=25):
    y, x = np.mgrid[-44:44, -44:44]
    line = np.exp(-((x / 18) ** 2 + (y / 5) ** 2))
    crop = (95 - 60 * line).round().astype(np.uint8)
    return np.repeat(crop[None], count, axis=0)


def test_fitted_translation_matches_penalized_least_squares():
    rng = np.random.default_rng(17)
    before, after = rng.normal(size=(2, 4, 10, 14))
    fit = quiet.residual(before, after)
    for i, (a, b) in enumerate(zip(before, after)):
        # Independent full linear system, including the two penalty rows.
        mid = (a + b) / 2
        g = np.stack([v[1:-1, 1:-1].ravel() for v in np.gradient(mid)], axis=1)
        design = np.vstack([g - g.mean(0), np.eye(2) * np.sqrt(96 * .001)])
        target = np.r_[(b - a)[1:-1, 1:-1].ravel(), 0, 0]
        shift = np.linalg.lstsq(design, target, rcond=None)[0]
        assert fit[i] == pytest.approx(np.linalg.norm(design @ shift - target) / np.sqrt(96))


def test_exposure_gain_and_small_translation():
    frames = mouth()
    frames[1::2] = frames[1::2] * 2 + 7
    result = quiet.measure(frames)
    assert result.raw > .5 and result.peak == pytest.approx(0)
    frames[1::2] = np.roll(frames[1::2], 2, axis=2)
    result = quiet.measure(frames)
    assert result.raw > .5 and 0 < result.peak < quiet.LIMIT
    assert result.quiet


@pytest.mark.parametrize("index", [0, 187, -1])
def test_single_distinct_pose_keeps_entire_long_message(index):
    frames = mouth(375)
    frames[index, 38:50, 32:56] = 8
    result = quiet.measure(frames)
    assert result.peak > quiet.LIMIT and not result.quiet


def test_adjacent_pair_protects_periodic_motion():
    frames = mouth()
    frames[::4, 38:50, 32:56] = 8
    np.testing.assert_array_equal(frames[4:], frames[:-4])
    assert quiet.measure(frames).peak > quiet.LIMIT


def test_same_threshold_fixture_as_swift_quiet_hold():
    frames = mouth() + 7
    opening = frames[-1, 38:50, 32:56]
    opening += 11
    opening.flat[:52] += 1
    assert quiet.measure(frames).peak == pytest.approx(.17998521965264125)
    assert quiet.measure(frames).quiet
    opening.flat[52] += 1
    assert quiet.measure(frames).peak == pytest.approx(.18004299960836756)
    assert not quiet.measure(frames).quiet


def test_short_or_one_low_contrast_frame_bypasses_shape_check():
    assert quiet.measure(mouth(24)).peak is None
    assert quiet.measure(mouth(25)).quiet
    frames = mouth()
    frames[11] = 50
    result = quiet.measure(frames)
    assert result.peak is None and not result.quiet
    assert not quiet.Motion(raw=2, peak=.18).quiet


def test_frozen_mouth_boundary_and_inactive_borders():
    frames = mouth()
    frames[-1, 28:60, 20:44] += 1  # 12 of 24 blocks
    frames[0, :24] = 255
    frames[-1, :, :16] = 255
    assert quiet.measure(frames).raw == .5
    frames[-1, 28, 20] += 1
    assert quiet.measure(frames).raw > .5
    assert quiet.measure(frames).quiet


@pytest.mark.parametrize("invalid", [mouth(4), mouth(376), mouth()[:, :-1], mouth().astype(float)])
def test_invalid_inputs(invalid):
    with pytest.raises(ValueError):
        quiet.measure(invalid)


def test_crop_integrity_checked_before_measurement(tmp_path):
    data = mouth().tobytes()
    row = dict(id="take", from_frame=5, to_frame=30, sha256=sha256(data).hexdigest())
    path = tmp_path / "take.gray"
    path.write_bytes(data)
    assert quiet.score(tmp_path, row).quiet
    path.write_bytes(data[::-1])
    with pytest.raises(ValueError, match="fingerprint"):
        quiet.score(tmp_path, row)
    path.write_bytes(data[1:])
    with pytest.raises(ValueError, match="crop"):
        quiet.score(tmp_path, row)


def test_nested_negative_denominators_and_positive_bypasses(monkeypatch, tmp_path):
    # The same controls occur in multiple groups. Each gets its own rate.
    keep, quiet_clip, bypass = quiet.Motion(1, .25), quiet.Motion(1, .11), quiet.Motion(1, None)
    groups = dict(full=[keep], edges=[keep, quiet_clip], closed=[quiet_clip])
    controls = [dict(group=k, take=1, i=i) for k, rows in groups.items() for i in range(len(rows))]
    monkeypatch.setattr(quiet.rest_hold, "verify", lambda folder: {k: len(v) for k, v in groups.items()})
    monkeypatch.setattr(quiet, "checked", lambda *args: json.dumps(dict(clips=controls)))
    tal = [dict(result=r, id="TaL80_01ma_01_sil", frames=51) for r in [keep] * 96 + [quiet_clip]]
    phone = [dict(result=bypass, speaker=1, frames=50)] * 368
    monkeypatch.setattr(quiet, "messages", lambda root, historical: [
        ("tal_dev", None, tal), ("phone_dev", None, phone)])
    monkeypatch.setattr(quiet, "score", lambda folder, r: r["result"] if folder is None
                        else groups[r["group"]][r["i"]])
    report = quiet.audit(tmp_path)
    assert report["all_messages"]["quiet"] == 1
    assert report["all_messages"]["bypassed"] == 368
    assert report["all_messages"]["speakers_with_quiet"] == 1
    assert report["up_to_two_seconds"]["clips"] == 368
    assert report["development_controls"]["edges"]["speakers"] == 1
    assert report["development_controls"]["edges"]["speakers_with_kept"] == 1
    assert report["phone_lowest_raw_decile"]["clips"] == 37
    for name, rate in (("full", 0), ("edges", .5), ("closed", 1)):
        assert report["balanced_accuracy"][name] == pytest.approx((464 / 465 + rate) / 2)
