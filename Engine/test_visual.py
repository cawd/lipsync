"""Deterministic image-contract tests."""

import numpy as np
import pytest

from visual import _pixels


def test_face_and_lip_order_and_normalization():
    # Center crops can be views of a larger frame with a non-contiguous stride.
    frames = np.arange(3 * 96 * 96, dtype=np.uint8).reshape(3, 96, 96)
    lips = frames[:, 4:92, 4:92]
    face = 255 - lips
    expected = (np.stack([face, lips]).astype(np.float32) / 255 - 0.421) / 0.165
    np.testing.assert_allclose(np.asarray(_pixels(lips, face)), expected, atol=1e-6)
    np.testing.assert_allclose(np.asarray(_pixels(lips, None)), expected[1:], atol=1e-6)


def test_reject_invalid_frames():
    valid = np.zeros((2, 88, 88), dtype=np.uint8)
    for bad in (valid[:0], valid[0], valid[:, :-1], valid.astype(np.float32)):
        with pytest.raises(ValueError, match="uint8"):
            _pixels(bad, None)
        with pytest.raises(ValueError, match="uint8"):
            _pixels(valid, bad)
    with pytest.raises(ValueError, match="frame counts"):
        _pixels(valid, valid[:1])
