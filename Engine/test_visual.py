"""Deterministic image-contract tests and optional real-weight MLX/CPU parity."""

import importlib.util
from pathlib import Path

import numpy as np
import pytest

from visual import Visual, _pixels


HERE = Path(__file__).resolve().parent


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


@pytest.fixture(scope="module")
def encoders():
    checkpoint = HERE / "models" / "visual.safetensors"
    reference = HERE.parent / "Reference" / "server" / "flare_eval.py"
    if not checkpoint.exists() or not reference.exists():
        pytest.skip("Requires prepared FLARE weights and the Reference checkout")
    pytest.importorskip("torch")
    from safetensors import safe_open

    spec = importlib.util.spec_from_file_location("flare_eval", reference)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    mlx_encoder = Visual(checkpoint)
    # Both runtimes start from the converted checkpoint. Keep CPU math in
    # float32 to measure loss from half precision separately from conversion.
    cpu_encoder = module.Flare.__new__(module.Flare)
    cpu_encoder.depth = 18
    with safe_open(checkpoint, framework="pt", device="cpu") as weights:
        cpu_encoder.w = {key: weights.get_tensor(key).float() for key in mlx_encoder.w}
    return mlx_encoder, cpu_encoder


@pytest.mark.parametrize("dual", [False, True], ids=["lip", "face-lip"])
def test_encoder_matches_torch_cpu(encoders, dual):
    import torch

    model, reference = encoders
    rng = np.random.default_rng(2026)
    lips = rng.integers(256, size=(21, 88, 88), dtype=np.uint8)
    face = rng.integers(256, size=lips.shape, dtype=np.uint8) if dual else None
    with torch.inference_mode():
        expected = reference.encode(
            torch.from_numpy(lips), face=torch.from_numpy(face) if dual else None
        ).numpy()
    actual = np.asarray(model.encode(lips, face))
    assert actual.shape == (len(lips), 768)
    assert actual.dtype == np.float16
    error = np.linalg.norm(actual - expected, axis=1) / np.linalg.norm(expected, axis=1)
    # Bound relative L2 for every frame, including temporal padding at the edges.
    assert error.max() < 0.01
