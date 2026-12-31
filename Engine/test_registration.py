import numpy as np
import pytest

from registration import _fit, _steady, _warp, variants


def _texture():
    y, x = np.indices((88, 88), np.float32)
    values = 128 + 35*np.cos(.21*x) + 22*np.sin(.37*y) + 18*np.sin(.41*y - .2*x)
    return np.tile(np.rint(values).astype(np.uint8), (15, 1, 1))


def test_similarity_recovery_and_fusion():
    mesh = _texture()
    # Independent backward mapping around the pixel midpoint with known
    # translation, scale, and rotation. Boundaries are edge-replicated.
    y, x = np.indices((88, 88), np.float32) - 43.5
    u = 43.5 - 1 + .86*x - .03*y
    v = 43.5 + 2 + .86*y + .03*x
    values = 128 + 35*np.cos(.21*u) + 22*np.sin(.37*v) + 18*np.sin(.41*v - .2*u)
    guide = np.tile(np.rint(values).astype(np.uint8), (15, 1, 1))
    known = np.tile([-1, 2, -.14, .03], (len(mesh), 1)).astype(np.float32)
    observed = _fit(mesh, guide)
    np.testing.assert_allclose(observed[:, :2], known[:, :2], atol=.05)
    np.testing.assert_allclose(observed[:, 2:], known[:, 2:], atol=.003)
    outputs = {k: (l, f) for k, l, f in variants(mesh, mesh, guide, guide)}
    expected = _warp(mesh, known * .5)
    assert outputs.keys() == {'fused_lips', 'fused_both', 'steady_mesh'}
    for name, (lips, face) in outputs.items():
        assert lips.dtype == face.dtype == np.uint8
        assert lips.shape == face.shape == mesh.shape
        if name != 'steady_mesh':
            np.testing.assert_allclose(lips, expected, atol=2)
        if name == 'fused_both':
            np.testing.assert_array_equal(face, lips)
        else:
            np.testing.assert_array_equal(face, mesh)


def test_reject_uninformative_guide_and_preserve_frame_identity():
    mesh = _texture()
    blank = np.broadcast_to(np.arange(len(mesh), dtype=np.uint8)[:, None, None], mesh.shape)
    for _, lips, face in variants(mesh, blank, blank, blank):
        np.testing.assert_array_equal(lips, mesh)
        np.testing.assert_array_equal(face, blank)
    with pytest.raises(ValueError):
        list(variants(mesh, mesh, mesh[:-1], mesh))


def test_small_camera_jitter_removed():
    source = _texture()
    motion = np.zeros((len(source), 4), np.float32)
    motion[:, 0] = np.arange(len(source)) % 2 * 2 - 1
    moving = _warp(source, motion)
    stabilized = _steady(moving)
    def jitter(clip):
        return np.diff(clip.astype(float), axis=0).std()
    assert jitter(stabilized) < .2 * jitter(moving)
