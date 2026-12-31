"""Offline alignment experiments on paired 25 Hz luma clips.

Fit geometry from corresponding exposures. Each output patch samples a
single exposure once, avoiding ghosted lips from averaging two views.
"""
import numpy as np


def _sample(frames, x, y):
    limit = frames.shape[-1] - 1
    x, y = np.clip(x, 0, limit), np.clip(y, 0, limit)
    i = np.minimum(x.astype(np.int32), limit - 1)
    j = np.minimum(y.astype(np.int32), limit - 1)
    t = np.arange(len(frames))[:, None]
    u, v = x - i.astype(np.float32), y - j.astype(np.float32)
    return ((1 - v) * ((1 - u) * frames[t, j, i] + u * frames[t, j, i + 1])
            + v * ((1 - u) * frames[t, j + 1, i] + u * frames[t, j + 1, i + 1]))


def _coords(x, y, params):
    tx, ty, zoom, roll = params.T[:, :, None]
    return x + tx + zoom*x - roll*y, y + ty + zoom*y + roll*x


def _fit(source, guide):
    """Linearized similarity, output in source pixels relative to guide."""
    p = np.zeros((len(source), 4), dtype=np.float32)
    for stride in (4, 2):
        n = 88 // stride
        def pool(data):
            blocks = data.reshape(len(data), n, stride, n, stride)
            return blocks.mean((2, 4), dtype=np.float32)
        a, b = pool(source), pool(guide)
        center = (n - 1) / 2
        y, x = np.indices((n, n), np.float32) - center
        interior = np.hypot(x, y) < n * .41
        x, y = x[interior] * stride, y[interior] * stride
        dy, dx = np.gradient(b, axis=(1, 2))
        dx, dy = dx[:, interior]/stride, dy[:, interior]/stride
        J = np.stack([dx, dy, dx*x + dy*y, dy*x - dx*y], axis=1)
        regularize = np.diag(np.array([100, 100, 40000, 40000], np.float32))
        update = np.linalg.solve(J @ J.transpose(0, 2, 1) + regularize, J)
        target = b[:, interior]
        for _ in range(4):
            u, v = _coords(x, y, p)
            residual = target - _sample(a, u / stride + center, v / stride + center)
            p += np.einsum('bij,bj->bi', update, residual)
        p = np.clip(p, [-8., -8., -.24, -.12], [8., 8., .24, .12]).astype(np.float32)
    u, v = _coords(x, y, p)
    error = target - _sample(a, u / stride + center, v / stride + center)
    bad = np.std(target, axis=1) < 5
    bad |= np.mean(error**2, axis=1) > .15 * np.var(target, axis=1)
    p[bad] = 0
    return p


def _smooth(delta):
    # Five exposures, symmetric to avoid lag.
    padded = np.pad(delta, ((2, 2), (0, 0)), mode='edge')
    return (padded[:-4] + 4*padded[1:-3] + 6*padded[2:-2] + 4*padded[3:-1] + padded[4:])/16


def _warp(data, params):
    y, x = np.indices((88, 88), np.float32).reshape(2, -1) - 43.5
    u, v = _coords(x, y, params)
    warped = _sample(data, u + 43.5, v + 43.5)
    return np.rint(warped).clip(0, 255).astype(np.uint8).reshape(data.shape)


def _steady(data):
    # Recover the local camera trajectory. Correct only high frequency
    # changes in the rigid transform, preserving sustained articulation.
    trajectory = np.zeros((len(data), 4), np.float32)
    trajectory[1:] = _fit(data[1:], data[:-1]).cumsum(0)
    return _warp(data, trajectory - _smooth(trajectory))


def variants(lips, face, rgb_lips, rgb_face):
    """Yield (label, lips, face) for the paired offline experiment."""
    for clip in (lips, face, rgb_lips, rgb_face):
        if (clip.shape != (len(lips), 88, 88) or clip.dtype != np.uint8
                or not 10 <= len(clip) <= 200):
            raise ValueError("Expected matching 25 Hz grayscale crops")
    mouth = _warp(lips, .5 * _smooth(_fit(lips, rgb_lips)))
    yield 'fused_lips', mouth, face
    head = _warp(face, .5 * _smooth(_fit(face, rgb_face)))
    yield 'fused_both', mouth, head
    yield 'steady_mesh', _steady(lips), _steady(face)
