"""Synthetic checks for mixing projected streams before contextual encoding."""

from pathlib import Path

import mlx.core as mx
import numpy as np
import pytest

from fusion import fuse
from visual import Visual


class Probe(Visual):
    def __init__(self):
        self.inputs = []
        self.calls = 0

    def _streams(self, lips, face):
        self.inputs.append((lips, face))
        return mx.array(np.stack([np.zeros(len(lips)), face[:, 0, 0], lips[:, 0, 0]],
                                 axis=-1), dtype=mx.float16)

    def _encode_streams(self, streams):
        self.calls += 1
        return streams


@pytest.fixture
def clips():
    return tuple(np.full((3, 88, 88), value, np.uint8) for value in (10, 20, 30, 80))


@pytest.mark.parametrize("weight", [0.0, 0.25, 0.5, 1.0])
def test_fusion_uses_one_context_pass(clips, weight):
    model = Probe()
    clips[0][1] += 4
    mixed = fuse(model, *clips, weight=weight)
    assert mixed.dtype == mx.float16
    expected = np.tile([0, 20 + weight * 60, 10 + weight * 20], (3, 1))
    expected[1, 2] += 4 * (1 - weight)
    np.testing.assert_array_equal(np.asarray(mixed), expected)
    assert model.calls == 1
    assert len(model.inputs) == (1 if weight in (0, 1) else 2)


def test_fusion_refuses_invalid_or_unmatched_inputs(clips):
    model = Probe()
    for weight in (-0.01, 1.01, float("nan"), True, None):
        with pytest.raises(ValueError, match="weight"):
            fuse(model, *clips, weight=weight)
    for bad in (None, clips[-1][:2], clips[-1][:, 1:], clips[-1].astype(np.float32)):
        with pytest.raises(ValueError, match="synchronized"):
            fuse(model, *clips[:3], bad)
    assert not model.inputs


def test_duplicate_pair_preserves_encoder_output(clips):
    checkpoint = Path(__file__).resolve().parent / "models" / "visual.safetensors"
    if not checkpoint.exists():
        pytest.skip("Requires prepared visual weights")
    model = Visual(checkpoint)
    lips, face = clips[:2]
    lips[1, 25:45] = 138
    actual = np.asarray(fuse(model, lips, face, lips, face))
    expected = np.asarray(model.encode(lips, face))
    assert actual.shape == (3, 768)
    np.testing.assert_array_equal(actual, expected)
