"""MLX inference for FLARE Large's visual encoder, one utterance at a time.

Architecture: github.com/jxzhanggg/FLARE at 7c8f76c, exp_22_2_large.
Input is the synchronized, center-cropped output of the 25 Hz image pipeline.
"""

from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import numpy as np


def _pixels(lips: np.ndarray, face: np.ndarray | None) -> mx.array:
    views = (lips,) if face is None else (face, lips)
    for view in views:
        if view.dtype != np.uint8 or view.ndim != 3 or view.shape[1:] != (88, 88) or not len(view):
            raise ValueError("Expected nonempty uint8 video [T, 88, 88]")
    if face is not None and face.shape != lips.shape:
        raise ValueError("Face and lip frame counts differ")
    pixels = mx.stack([mx.array(view) for view in views])
    return (pixels.astype(mx.float32) / 255.0 - 0.421) / 0.165


class Visual:
    def __init__(self, path: Path):
        weights = mx.load(str(path))
        projection = weights.get("post_extract_proj.weight")
        if projection is None or projection.shape != (768, 2304) or projection.dtype != mx.float16:
            raise ValueError("Expected converted FLARE Large visual weights")
        self.w = {}
        for name, weight in weights.items():
            if not name.startswith(("feature_extractor_video_", "encoder.layers.",
                                    "post_extract_proj.", "layer_norm.")):
                continue
            if name.startswith("feature_extractor_video_face.resnet."):
                continue  # The two frontends share one ConvNeXt trunk.
            if weight.ndim >= 3:
                # PyTorch convolution kernels OI... -> MLX O...I.
                weight = mx.contiguous(mx.moveaxis(weight, 1, -1))
            self.w[name] = weight
        mx.eval(self.w)

    def _linear(self, x, name):
        w = self.w[name + ".weight"]
        bias = self.w.get(name + ".bias")
        return x @ w.T if bias is None else mx.addmm(bias, x, w.T)

    def _norm(self, x, name, eps=1e-6):
        return mx.fast.layer_norm(x, self.w[name + ".weight"], self.w[name + ".bias"], eps)

    def _rms(self, x, name):
        return mx.fast.rms_norm(x, self.w[name + ".weight"], 1e-6)

    def _frontend(self, pixels):
        # [views, T, H, W]. Keep views separate until after the temporal conv.
        stem = "feature_extractor_video_lip.resnet."
        kernel = self.w[stem + "frontend3D.0.weight"]
        x = mx.conv3d(pixels[..., None].astype(kernel.dtype), kernel,
                      stride=(1, 4, 4), padding=(2, 0, 0))
        x = self._norm(x.flatten(0, 1), stem + "frontend3D.1")
        trunk = stem + "trunk."
        for stage in range(4):
            if stage:
                down = f"{trunk}downsample_layers.{stage}."
                x = self._norm(x, down + "0")
                x = mx.conv2d(x, self.w[down + "1.weight"], stride=2,
                              padding=int(stage == 2)) + self.w[down + "1.bias"]
            for block in range(2):
                p = f"{trunk}stages.{stage}.{block}."
                kernel = self.w[p + "dwconv.weight"]
                y = mx.conv2d(x, kernel, padding=kernel.shape[1] // 2,
                              groups=x.shape[-1]) + self.w[p + "dwconv.bias"]
                y = self._norm(y, p + "norm")
                y = nn.gelu(self._linear(y, p + "pwconv1"))
                x = x + self.w[p + "gamma"] * self._linear(y, p + "pwconv2")
        x = self._norm(x.mean(axis=(1, 2)), trunk + "norm")
        return x.reshape(*pixels.shape[:2], -1)

    def _streams(self, lips, face):
        features = self._frontend(_pixels(lips, face))
        lip_features = self._linear(features[-1], "feature_extractor_video_lip.proj")
        silent = mx.zeros_like(lip_features)
        face_features = silent if face is None else self._linear(
            features[0], "feature_extractor_video_face.proj"
        )
        # The checkpoint expects [audio, face, lip], even with audio disabled.
        return mx.concatenate([silent, face_features, lip_features], axis=-1)

    def _attention(self, x, p):
        def heads(proj):
            y = self._linear(x, p + proj + "_proj")
            return y.reshape(1, len(x), -1, 64).transpose(0, 2, 1, 3)

        def rotate(y):
            return mx.fast.rope(y, 64, traditional=False, base=1e6, scale=1.0, offset=0)

        # Full-context grouped-query attention, 12 query heads and 2 KV heads.
        y = mx.fast.scaled_dot_product_attention(
            rotate(heads("q")), rotate(heads("k")), heads("v"), scale=0.125
        )
        return self._linear(y[0].swapaxes(0, 1).reshape(len(x), -1), p + "o_proj")

    def _mlp(self, x, p):
        hidden = nn.silu(self._linear(x, p + "gate_proj")) * self._linear(x, p + "up_proj")
        return self._linear(hidden, p + "down_proj")

    def _temporal(self, x, p):
        y = nn.glu(self._linear(self._rms(x, p + "0"), p + "1"))
        kernel = self.w[p + "4.conv.weight"]
        y = mx.conv1d(y[None], kernel, padding=7, groups=y.shape[-1])[0]
        y = self._rms(y + self.w[p + "4.conv.bias"], p + "6")
        return self._linear(nn.silu(y), p + "8")

    def encode(self, lips: np.ndarray, face: np.ndarray | None = None) -> mx.array:
        """Return one 768-dimensional embedding per input frame."""
        return self._encode_streams(self._streams(lips, face))

    def _encode_streams(self, streams: mx.array) -> mx.array:
        x = self._linear(self._norm(streams, "layer_norm", 1e-5), "post_extract_proj")
        for index in range(18):
            p = f"encoder.layers.{index}."
            x = x + 0.5 * self._mlp(self._rms(x, p + "input_layernorm1"), p + "mlp1.")
            x = x + self._attention(self._rms(x, p + "input_layernorm2"), p + "self_attn.")
            x = x + self._temporal(x, p + "conv.net.")
            x = x + 0.5 * self._mlp(self._rms(x, p + "input_layernorm3"), p + "mlp2.")
            x = self._rms(x, p + "post_layernorm")
        return x


def _same_start(old, new):
    if old is None or new is None:
        return old is new
    return (new.dtype == old.dtype and new.shape[1:] == old.shape[1:]
            and len(new) >= len(old) and np.array_equal(old, new[:len(old)]))


class StreamCache:
    """Reuse front-end features while a hold grows. Holds one clip in memory only.

    The front end mixes each frame with two neighbors on either side, so every
    frame except the last two of a prefix is final once later frames arrive.
    """
    MARGIN = 2

    def __init__(self, visual: Visual):
        self.visual = visual
        self._saved = None

    def clear(self):
        self._saved = None

    def _weights(self):
        return [w for name, w in self.visual.w.items() if name.startswith("feature_extractor_video_")]

    def encode(self, lips: np.ndarray, face: np.ndarray | None = None, *, keep=True) -> mx.array:
        """Same result as `Visual.encode`. `keep=False` reuses features and then forgets them."""
        saved, self._saved = self._saved, None
        weights = self._weights()
        streams = None
        if saved is not None:
            old_lips, old_face, old_weights, old_streams = saved
            kept = len(old_lips) - self.MARGIN
            if (kept > self.MARGIN and len(weights) == len(old_weights)
                    and all(a is b for a, b in zip(weights, old_weights))
                    and (face is None or len(face) == len(lips))
                    and _same_start(old_lips, lips) and _same_start(old_face, face)):
                if len(lips) == len(old_lips):
                    streams = old_streams
                else:
                    start = kept - self.MARGIN
                    tail = self.visual._streams(lips[start:], None if face is None else face[start:])
                    streams = mx.concatenate([old_streams[:kept], tail[self.MARGIN:]])
        if streams is None:
            if not keep:
                return self.visual.encode(lips, face=face)
            streams = self.visual._streams(lips, face)
        features = self.visual._encode_streams(streams)
        if keep:
            mx.eval(streams, features)
            self._saved = (lips.copy(), None if face is None else face.copy(), weights, streams)
        return features
