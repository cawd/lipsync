"""Offline crop geometry ablations using only the sampled mesh views."""
import numpy as np


def crop(video, scale, dx=0.0, dy=0.0):
    """Resample a centered square with constant source-pixel offsets.

    scale is the fraction of the original field of view. The same sampling
    grid applies to every frame, preserving the timing of mouth motion.
    """
    if video.ndim != 3 or video.shape[1:] != (88, 88) or video.dtype != np.uint8:
        raise ValueError("Expected uint8 [T,88,88]")
    if not 0 < scale <= 1.1 or not np.isfinite([dx, dy]).all():
        raise ValueError("Invalid crop geometry")
    grid = (np.arange(88, dtype=np.float32) - 43.5) * scale + 43.5

    def sample(data, axis, offset):
        p = np.clip(grid + offset, 0, 87)
        left = p.astype(np.intp)
        weight = (p - left).astype(np.float32)
        if axis == 1:
            weight = weight[:, None]
        return (np.take(data, left, axis) * (1 - weight)
                + np.take(data, np.minimum(left + 1, 87), axis) * weight)

    return np.rint(sample(sample(video, 2, dx), 1, dy)).astype(np.uint8)


def variants(lips, face, rgb_lips, rgb_face):
    """Separate framing from changes in tracking.

    On the development set, the median image registration from Vision
    coordinates into mesh crops had face scale 0.857, center (+1.1,+1.0)
    and lip scale 0.968, center (-0.65,-0.55). Round the estimates and test
    halfway and full corrections. No frame-specific Vision data is needed.
    """
    halfway = crop(face, 0.93, 0.5, 0.5)
    yield "face_mid", lips, halfway
    yield "face_tight", lips, crop(face, 0.86, 1, 1)
    yield "both_mid", crop(lips, 0.985, -0.3, -0.3), halfway
    yield "lip_tight", crop(lips, 0.97, -0.6, -0.6), face
    # Approximate wider context by extending the edges. No new pixels
    # outside the recorded region are available for this offline test.
    yield "lip_wide", crop(lips, 1.05), face
    yield "face_wide", lips, crop(face, 1.08)
    yield "lower", crop(lips, 1, 0, 3), face
    yield "upper", crop(lips, 1, 0, -3), face
