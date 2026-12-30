"""Inference-only visual path of the high-resource USR 2.0 Huge checkpoint.

Architecture reference: https://github.com/ahaliassos/usr2/tree/e9e9c94e8d827efbb28e9a4b9d5d2d97a583b129
One unpadded 25 Hz video per encoder pass. Only the decoder beam is batched.
"""
import math

import torch
from torch import nn
from torch.nn import functional as F


def sinusoids(positions, width):
    rates = torch.exp(torch.arange(0, width, 2, dtype=torch.float32) * (-math.log(10000.) / width))
    angle = positions.float()[:, None] * rates
    return torch.stack((angle.sin(), angle.cos()), dim=-1).flatten(1)


def norm(width):
    return nn.LayerNorm(width, eps=1e-12)


class Residual(nn.Module):
    def __init__(self, channels, width):
        super().__init__()
        stride = 1 if channels == width else 2
        self.conv1 = nn.Conv2d(channels, width, 3, stride, 1, bias=False)
        self.bn1 = nn.BatchNorm2d(width)
        self.conv2 = nn.Conv2d(width, width, 3, 1, 1, bias=False)
        self.bn2 = nn.BatchNorm2d(width)
        self.downsample = nn.Identity() if stride == 1 else nn.Sequential(
            nn.Conv2d(channels, width, 1, stride, bias=False), nn.BatchNorm2d(width))

    def forward(self, x):
        h = F.silu(self.bn1(self.conv1(x)))
        return F.silu(self.bn2(self.conv2(h)) + self.downsample(x))


class Frontend(nn.Module):
    def __init__(self):
        super().__init__()
        self.frontend3D = nn.Sequential(
            nn.Conv3d(1, 64, (5, 7, 7), (1, 2, 2), (2, 3, 3), bias=False),
            nn.BatchNorm3d(64), nn.SiLU(), nn.MaxPool3d((1, 3, 3), (1, 2, 2), (0, 1, 1)))
        self.trunk = nn.Sequential()
        channels = 64
        for i, width in enumerate((64, 128, 256, 512), 1):
            self.trunk.add_module(f"layer{i}", nn.Sequential(Residual(channels, width), Residual(width, width)))
            channels = width

    def forward(self, video):
        batch, length = video.shape[:2]
        x = self.frontend3D(video.unsqueeze(1)).transpose(1, 2).flatten(0, 1)
        return F.adaptive_avg_pool2d(self.trunk(x), 1).reshape(batch, length, 512)


class Attention(nn.Module):
    def __init__(self, width, heads, relative=False):
        super().__init__()
        self.heads = heads
        self.linear_q = nn.Linear(width, width)
        self.linear_k = nn.Linear(width, width)
        self.linear_v = nn.Linear(width, width)
        self.linear_out = nn.Linear(width, width)
        if relative:
            self.linear_pos = nn.Linear(width, width, bias=False)
            self.pos_bias_u = nn.Parameter(torch.zeros(heads, width // heads))
            self.pos_bias_v = nn.Parameter(torch.zeros(heads, width // heads))

    def split(self, x):
        return x.unflatten(-1, (self.heads, -1)).transpose(1, 2)

    def kv(self, x):
        return torch.stack((self.split(self.linear_k(x)), self.split(self.linear_v(x))), 1)

    def forward(self, x, kv, positions=None):
        q = self.split(self.linear_q(x))
        k, v = kv.unbind(1)
        if positions is None:
            scores = q @ k.transpose(-1, -2)
        else:
            # Relative positions descend from T-1 to 1-T. Offset each row by
            # T-1-i to get the dot products at relative distance i-j.
            p = self.split(self.linear_pos(positions))
            rel = (q + self.pos_bias_v[:, None]) @ p.transpose(-1, -2)
            length = q.size(2)
            shifted = F.pad(rel, (1, 0)).flatten(2)[:, :, length:].view_as(rel)
            scores = (q + self.pos_bias_u[:, None]) @ k.transpose(-1, -2) + shifted[..., :length]
        values = (scores / math.sqrt(q.size(-1))).softmax(-1) @ v
        return self.linear_out(values.transpose(1, 2).flatten(2))


class FeedForward(nn.Module):
    def __init__(self, width):
        super().__init__()
        self.w_1 = nn.Linear(width, 4 * width)
        self.w_2 = nn.Linear(4 * width, width)

    def forward(self, x):
        return self.w_2(F.relu(self.w_1(x)))


class EncoderLayer(nn.Module):
    def __init__(self, width, heads):
        super().__init__()
        self.norm_mha = norm(width)
        self.norm_ff = norm(width)
        self.self_attn = Attention(width, heads, relative=True)
        self.feed_forward = FeedForward(width)
        self.gamma_mha = nn.Parameter(torch.full((width,), .1))
        self.gamma_ff = nn.Parameter(torch.full((width,), .1))

    def forward(self, x, positions):
        h = self.norm_mha(x)
        x = x + self.gamma_mha * self.self_attn(h, self.self_attn.kv(h), positions)
        return x + self.gamma_ff * self.feed_forward(self.norm_ff(x))


class Encoder(nn.Module):
    def __init__(self, width, heads, layers):
        super().__init__()
        self.frontend_v = Frontend()
        self.linear_v = nn.Linear(512, width)
        self.encoders = nn.ModuleList(EncoderLayer(width, heads) for _ in range(layers))
        self.after_norm = norm(width)

    def forward(self, video):
        x = self.linear_v(self.frontend_v(video))
        _, length, width = x.shape
        x = x * math.sqrt(width)
        positions = sinusoids(torch.arange(length - 1, -length, -1), width).unsqueeze(0).to(x)
        for layer in self.encoders:
            x = layer(x, positions)
        return self.after_norm(x)


class DecoderLayer(nn.Module):
    def __init__(self, width, heads):
        super().__init__()
        self.norm1, self.norm2, self.norm3 = (norm(width) for _ in range(3))
        self.self_attn = Attention(width, heads)
        self.src_attn = Attention(width, heads)
        self.feed_forward = FeedForward(width)

    def forward(self, x, source, cache):
        h = self.norm1(x)
        kv = self.self_attn.kv(h)
        if cache is not None:
            kv = torch.cat((cache, kv), dim=-2)
        x = x + self.self_attn(h, kv)
        x = x + self.src_attn(self.norm2(x), source)
        return x + self.feed_forward(self.norm3(x)), kv


class Decoder(nn.Module):
    def __init__(self, width, heads, layers, vocab):
        super().__init__()
        self.embed = nn.Sequential(nn.Embedding(vocab, width))
        self.decoders = nn.ModuleList(DecoderLayer(width, heads) for _ in range(layers))
        self.after_norm = norm(width)
        self.out_layer_v = nn.Linear(width, vocab)

    def bind(self, memory):
        """Share encoder keys/values across tokens and beams of this clip only."""
        width = memory.size(-1)
        source = [layer.src_attn.kv(memory) for layer in self.decoders]
        positions = sinusoids(torch.arange(max(72, memory.size(1))), width).to(memory)

        def step(ids, cache):
            x = self.embed(ids[:, -1:]) * math.sqrt(width) + positions[ids.size(1) - 1]
            updated = []
            for i, layer in enumerate(self.decoders):
                x, kv = layer(x, source[i], None if cache is None else cache[i])
                updated.append(kv)
            return self.out_layer_v(self.after_norm(x[:, 0])).log_softmax(-1), updated
        return step


class Visual(nn.Module):
    def __init__(self, width=1280, heads=16, encoder_layers=32, decoder_layers=9, vocab=1049):
        super().__init__()
        self.encoder = Encoder(width, heads, encoder_layers)
        self.decoder = Decoder(width, heads, decoder_layers, vocab)
        self.ctc_v = nn.Module()
        self.ctc_v.ctc_lo = nn.Linear(width, vocab)


def visual_state(state):
    excluded = ("encoder.frontend_a.", "encoder.linear_a.", "encoder.linear_av.",
                "decoder.out_layer_a.", "decoder.out_layer_av.", "ctc_a.", "ctc_av.")
    result = {}
    for name, value in state.items():
        name = name.removeprefix("_orig_mod.")
        if not name.startswith("model.backbone."):
            continue
        name = name.removeprefix("model.backbone.")
        if name.startswith(excluded):
            continue
        if name in result:
            raise ValueError("Duplicate backbone key")
        result[name] = value
    return result


def load_verified(checkpoint, device):
    """Caller verifies the full SHA-256 before entering this restricted loader."""
    with torch.device("meta"):
        model = Visual()
    state = visual_state(torch.load(checkpoint, weights_only=True, map_location="cpu", mmap=True))
    expected = model.state_dict()
    if state.keys() != expected.keys() or any(state[k].dtype != v.dtype for k, v in expected.items()):
        raise ValueError("Unexpected USR 2.0 visual keys or tensor types")
    model.load_state_dict(state, strict=True, assign=True)
    return model.eval().requires_grad_(False).to(device)
