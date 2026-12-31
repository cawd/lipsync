import numpy as np
import pytest

from geometry import crop, variants


def test_identity_and_edge_extension():
    frames = np.random.default_rng(4).integers(0, 256, (3, 88, 88), dtype=np.uint8)
    np.testing.assert_array_equal(crop(frames, 1), frames)
    moved = crop(frames, 1, 1, -2)
    np.testing.assert_array_equal(moved[:, 2:, :-1], frames[:, :-2, 1:])
    np.testing.assert_array_equal(moved[:, 0, -1], frames[:, 0, -1])


def test_variants_preserve_coordinate_conventions_and_time():
    y, x = np.mgrid[:88, :88]
    frames = np.array([2*x, 2*y, 2*y], dtype=np.uint8)
    results = {k: (l, f) for k, l, f in variants(frames, frames, None, None)}
    assert set(results) == {"face_mid", "face_tight", "both_mid", "lip_tight",
                            "face_wide", "lip_wide", "lower", "upper"}
    for k, (lips, face) in results.items():
        for view in (lips, face):
            assert view.dtype == np.uint8 and view.shape == frames.shape
            np.testing.assert_array_equal(view[1], view[2])
        if k.startswith("face"):
            assert lips is frames
        if k.startswith("lip"):
            assert face is frames
    tight = results["face_tight"][1]
    np.testing.assert_allclose(tight[0], (x - 43.5) * 1.72 + 89, atol=0.501)
    np.testing.assert_allclose(tight[1], (y - 43.5) * 1.72 + 89, atol=0.501)


def test_reject_invalid_geometry():
    with pytest.raises(ValueError):
        crop(np.zeros((1, 88, 88), np.uint8), 0)
    with pytest.raises(ValueError):
        crop(np.zeros((1, 88, 89), np.uint8), 0.9)
