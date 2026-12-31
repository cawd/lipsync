"""Optional feature fusion for synchronized mesh and Vision crop pairs."""

from numbers import Real

import mlx.core as mx
import numpy as np

from visual import Visual


def fuse(visual: Visual, lips: np.ndarray, face: np.ndarray, rgb_lips: np.ndarray,
         rgb_face: np.ndarray, weight: float = 0.5) -> mx.array:
    """Return [T,768] using weight as the RGB share of each projected stream.

    Call only for matched frames with valid alignments. Each crop pair has
    its own spatial and temporal frontend pass, preserving sharp lip edges.
    The shared context encoder and downstream decoder each run once.
    """
    if not isinstance(weight, Real) or isinstance(weight, bool) or not 0 <= weight <= 1:
        raise ValueError("RGB weight must be in [0,1]")
    for clip in (lips, face, rgb_lips, rgb_face):
        if (not isinstance(clip, np.ndarray) or clip.ndim != 3 or clip.dtype != np.uint8
                or not len(clip) or clip.shape != (len(lips), 88, 88)):
            raise ValueError("Expected synchronized uint8 crops [T,88,88]")
    if weight == 0:
        return visual.encode(lips, face)
    if weight == 1:
        return visual.encode(rgb_lips, rgb_face)

    mesh = visual._streams(lips, face)
    rgb = visual._streams(rgb_lips, rgb_face)
    # Keep FLARE's [silent audio, face, lip] layout and round only once.
    alpha = float(weight)
    streams = mesh.astype(mx.float32) * (1 - alpha) + rgb.astype(mx.float32) * alpha
    return visual._encode_streams(streams.astype(mesh.dtype))
