"""Place each word of a finished reading in time, so overlapping windows can be joined.

FLARE has no frame-level output. Three cross-attention heads in the fourth
decoder layer follow the video closely. A forced pass over the chosen text
reads them, and a monotonic alignment turns them into one frame per word.
"""
import numpy as np

LAYER = 3
# (head, shift). Head 0 looks at a token while reading it back in, one step late.
HEADS = ((0, 1), (1, 0), (3, 0))


def attention(decoder, features, ids):
    """Cross-attention [len(ids), T] of the alignment heads for a forced reading."""
    import mlx.core as mx

    tokens = mx.array([[2] + list(ids)])
    length = tokens.shape[1]
    x = decoder.table[tokens] + decoder.positions[:length]
    future = mx.triu(mx.full((length, length), -mx.inf, dtype=mx.float32), k=1)
    memory = features.astype(decoder.table.dtype)[None, :, :]
    for i in range(LAYER + 1):
        layer = f"layers.{i}."
        name = layer + "self_attn"
        z = decoder._norm(x, name + "_layer_norm")
        q = decoder._heads(z, name + ".q_proj")
        k, v = decoder._kv(z, name)
        scores = ((q * (q.shape[-1] ** -0.5)) @ k.swapaxes(-2, -1)).astype(mx.float32) + future
        y = mx.softmax(scores, axis=-1, precise=True).astype(v.dtype) @ v
        x = x + decoder._linear(y.transpose(0, 2, 1, 3).reshape(x.shape), name + ".out_proj")
        name = layer + "encoder_attn"
        z = decoder._norm(x, name + "_layer_norm")
        q = decoder._heads(z, name + ".q_proj")
        k, v = decoder._kv(memory, name)
        weights = mx.softmax((q * (q.shape[-1] ** -0.5)) @ k.swapaxes(-2, -1), axis=-1, precise=True)
        if i == LAYER:
            break
        y = (weights @ v).transpose(0, 2, 1, 3).reshape(x.shape)
        x = x + decoder._linear(y, name + ".out_proj")
        z = decoder._norm(x, layer + "final_layer_norm")
        x = x + decoder._linear(mx.maximum(decoder._linear(z, layer + "fc1"), 0), layer + "fc2")
    heads = np.array(weights[0].astype(mx.float32))
    return np.mean([heads[h, shift:shift + len(ids)] for h, shift in HEADS], axis=0)


def segments(weights):
    """First frame of each token in the best monotonic split of [tokens, T]."""
    a = np.asarray(weights, dtype=np.float64)
    n, frames = a.shape
    a = (a - a.mean(1, keepdims=True)) / (a.std(1, keepdims=True) + 1e-6)
    begins = np.zeros((n, frames), bool)
    total = None
    for i in range(n):
        running = np.cumsum(a[i])
        before = np.full(frames, -1e18)
        if total is None:
            before[0] = 0
        else:
            before[1:] = total[:-1]
        gain = before - np.concatenate([[0], running[:-1]])
        best = np.maximum.accumulate(gain)
        begins[i] = gain >= best
        total = running + best
    starts, t = [0] * n, frames - 1
    for i in range(n - 1, -1, -1):
        while t > 0 and not begins[i, t]:
            t -= 1
        starts[i] = t
        t -= 1
    return starts


def centers(weights, spans):
    """Attention-weighted center frame of each word, given its token range."""
    weights = np.asarray(weights, dtype=np.float64)
    n, frames = weights.shape
    if n > frames:
        peaks = np.maximum.accumulate(weights.argmax(1))
        return [float(peaks[a:b].mean()) for a, b in spans]
    starts = segments(weights) + [frames]
    out = []
    for a, b in spans:
        lo, hi = starts[a], starts[b]
        mass = weights[a:b, lo:hi].sum(0)
        out.append(lo + float((mass * np.arange(hi - lo)).sum() / max(mass.sum(), 1e-12)))
    return out


def word_times(decoder, features, text):
    """One frame position per whitespace-separated word, or None if unknown."""
    ids, spans = [], []
    for word in text.split():
        pieces = decoder.tokenize(word)
        if not pieces:
            return None
        spans.append((len(ids), len(ids) + len(pieces)))
        ids.extend(pieces)
    if not ids or len(ids) >= len(decoder.positions):
        return None
    return [round(t, 1) for t in centers(attention(decoder, features, ids), spans)]
