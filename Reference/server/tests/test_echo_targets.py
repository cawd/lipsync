"""Small offline fixtures only. No external recordings, network or model."""
import io
import struct
from types import SimpleNamespace
import wave
import zlib

import numpy as np
import pytest

from prime import echo_targets as echo


def pcm_wave(samples, rate=echo.FS):
    out = io.BytesIO()
    with wave.open(out, "wb") as file:
        file.setnchannels(samples.shape[1])
        file.setsampwidth(2)
        file.setframerate(rate)
        file.writeframes(samples.astype("<i2").tobytes())
    return out.getvalue()


def test_member_is_train_only_and_crc_and_channels_must_match(monkeypatch):
    rec = dict(session=3, uid="mock", total=123456)
    path = "SoniSpeech_silent_train/session_003/audio.wav"
    values = np.arange(1000, dtype=np.int16).reshape(-1, 2)
    wav = pcm_wave(values)
    info = SimpleNamespace(file_size=len(wav), CRC=zlib.crc32(wav), filename=path, header_offset=0)
    header = bytearray(58 + len(path))
    header[:4] = b"PK\x03\x04"
    header[30:30+len(path)] = path.encode()
    struct.pack_into("<IIIHH", header, 14, info.CRC, len(wav), len(wav), len(path), 28)
    block = header + wav
    monkeypatch.setattr(echo, "fetch", lambda uid, total, start, length: block[start:start+length])
    actual, digest = echo.recording(rec, info)
    np.testing.assert_array_equal(actual, values)
    assert digest == echo.fingerprint(wav)
    with pytest.raises(ValueError, match="PCM"):
        echo.pcm(pcm_wave(values, rate=44100), 2)
    with pytest.raises(ValueError, match="PCM"):
        echo.pcm(wav, 1)
    block[-1] ^= 1
    with pytest.raises(ValueError, match="CRC"):
        echo.recording(rec, info)
    info.filename = path.replace("train", "eval")
    with pytest.raises(ValueError, match="member"):
        echo.recording(rec, info)


def test_reference_algorithm_phase_filter_and_linear_correlation():
    scipy = pytest.importorskip("scipy.signal")
    rng = np.random.default_rng(938)
    x = rng.normal(size=6417)
    tx = rng.normal(size=500)
    corr = np.correlate(x[:6000], tx, mode="full")[499:]
    np.testing.assert_allclose(echo.phase_energy(x, tx, block=1000),
                               np.abs(corr.reshape(-1, 500)).sum(axis=0), atol=1e-9)
    frames = x[:6000].reshape(-1, 500)
    np.testing.assert_allclose(echo.profiles(frames, tx), np.stack([
        np.correlate(f, tx, mode="full")[499:] for f in frames]), atol=1e-10)
    # Check the combined phase against a direct time-domain reference with
    # the published normalized frequencies and separate causal channel filters.
    samples = rng.integers(-25000, 25000, size=(6417, 2), dtype=np.int16)
    signals = (tx, tx[::-1])
    filtered, phase = echo.filter_session(samples, signals)
    energy = np.zeros(500)
    for i, limits in enumerate(echo.FREQUENCIES):
        b, a = scipy.butter(5, np.array(limits) / 50000., btype="band")
        for j in (0, 1):
            base = scipy.lfilter(b, a, samples[:, j]/32768.)
            np.testing.assert_allclose(filtered[2*i+j][0], base, atol=1e-9)
            profile = np.correlate(base[:6000], signals[i], mode="full")[499:]
            energy += np.abs(profile.reshape(-1, 500)).sum(axis=0)
    assert phase == (int(energy.argmax()) + 250) % 500


def test_selected_camera_pts_and_echo_bounds_exclude_other_cues():
    pytest.importorskip("scipy.fft")
    first = 4
    ticks = first + np.arange(30)
    selected = ticks[echo.crop.timeline(ticks/30)]
    cue = dict(ticks=selected, start=12500, end=111000)
    assert len(selected) == 25
    phase = 491
    span, left, right = echo.frame_windows(cue, phase, 120000)
    assert span.start >= cue["start"] and span.stop <= cue["end"]
    assert (span.start - phase) % 500 == (span.stop - phase) % 500 == 0
    assert np.all(right > left) and max(right-left) == 8
    # Naive per-frame oracle on exact 30 Hz camera PTS.
    rng = np.random.default_rng(118)
    x = rng.normal(size=120000)
    tx = rng.normal(size=500)
    features = echo.motion([(x, tx)] * 4, phase, cue)
    profiles = np.stack([np.correlate(row, tx, mode="full")[499:]
                         for row in x[span].reshape(-1, 500)])
    direct = np.abs(np.diff(np.abs(profiles), axis=0))[:, 220:380].reshape(-1, 40, 4)
    centers = np.arange(span.start + 500, span.stop, 500)*30
    expected = []
    for tick in selected:
        offset = centers - tick*100000
        expected.append(direct[(offset >= -60000) & (offset < 60000)].mean(axis=(0, 2)))
    assert features.shape == (25, 4, 40)
    np.testing.assert_allclose(features[:, 0], expected, atol=1e-10)
    x[:span.start] = x[span.stop:] = 100000
    np.testing.assert_array_equal(echo.motion([(x, tx)]*4, phase, cue), features)
    with pytest.raises(ValueError, match="coverage"):
        echo.frame_windows(cue, phase, 80000)


def test_camera_shift_diagnostic_uses_common_interior_and_handles_static(tmp_path):
    rng = np.random.default_rng(71)
    x = rng.integers(0, 200, size=(80, 88, 88), dtype=np.uint8)
    cue = dict(ticks=np.arange(80), sha256=echo.fingerprint(x.tobytes()))
    file = tmp_path / "fake.gray"
    file.write_bytes(x.tobytes())
    video = echo.video_activity(file, cue)
    activity = np.pad(video, (1, 1))
    aligned = echo.correlations(video, activity)
    shifted = echo.correlations(video, np.roll(activity, 5))
    assert echo.SHIFTS[aligned.argmax()] == 0 and echo.SHIFTS[shifted.argmax()] == 5
    assert echo.diagnostic([aligned])["zero_beats_distant"] == 1
    assert not echo.correlations(video*0, activity).any()


def test_calibration_removes_path_gain_and_pca_preserves_boundaries():
    rng = np.random.default_rng(11)
    inputs = [rng.lognormal(size=(n, 4, 40)) for n in (52, 61, 75)]
    base = echo.calibrate(inputs)
    scaled = echo.calibrate([x * np.array([1., 2., 3., .125])[None, :, None] for x in inputs])
    np.testing.assert_allclose(np.concatenate(base), np.concatenate(scaled), atol=1e-14)
    np.testing.assert_allclose(np.median(np.concatenate(base), axis=0), 0., atol=1e-14)
    targets, report = echo.reduce_rank(base)
    assert 0 < report["variance"] <= 1
    assert [x.shape for x in targets] == [(52, 32), (61, 32), (75, 32)]
    assert all(np.isfinite(x).all() and x.dtype == np.float32 and x.flags.c_contiguous for x in targets)
    np.testing.assert_allclose(np.concatenate(targets), np.concatenate(echo.reduce_rank(scaled)[0]), atol=1e-6)
    with pytest.raises(ValueError, match="invalid"):
        echo.calibrate([inputs[0] * 0])


def test_verified_reader_rejects_extra_changed_or_reordered_rows(tmp_path, monkeypatch):
    cues = [dict(id=f"train_{i:05}", session=1, ticks=np.arange(i+6), sha256=str(i)*64)
            for i in (1, 2)]
    monkeypatch.setattr(echo, "cohort", lambda *_: ([], cues))
    root = tmp_path / "derived"
    targets = [np.ones((i, 32), dtype="<f4") for i in (7, 8)]
    pin = echo.write_targets(root, cues, targets, {})
    read = lambda: echo.load_targets(root, tmp_path, tmp_path, pin)
    result = read()
    assert list(result) == [c["id"] for c in cues]
    np.testing.assert_array_equal(result[cues[1]["id"]], targets[1])
    with pytest.raises(ValueError, match="fresh"):
        echo.write_targets(root, cues, targets, {})
    with pytest.raises(ValueError, match="Fingerprint"):
        echo.load_targets(root, tmp_path, tmp_path, "0"*64)
    cues.reverse()
    with pytest.raises(ValueError, match="mismatch"):
        read()
    cues.reverse()
    extra = root / "audio.wav"
    extra.write_bytes(b"mock")
    with pytest.raises(ValueError, match="Extra"):
        read()
    extra.unlink()
    next(root.glob("*.npy")).write_bytes(b"mock")
    with pytest.raises(ValueError, match="Fingerprint"):
        read()
