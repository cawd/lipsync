"""One fixed USR 2.0 Huge visual-only fit on the 555 public TaL training clips.

From a fresh /work with the files used for usr_eval.py and extracted study.tar:
    python -Bu prime/usr_adapt.py --public-data-only --regression

Requires Python 3.11+ and BF16 CUDA PyTorch. No downloads, audio, upstream
Python or new dependencies. The five-pass fit has a 540 s training cap.
Score the full dev split once with both frozen width-six searches. Only a
matched-search win against the mixed reader permits the optional TaL test.
Keep the public source notices. No installation or automatic promotion.

USR publishes the units and token-ID manifests, but no original text encoder
(https://github.com/ahaliassos/usr2/issues/2). The additive scores below are
an approximation. To reproduce them from the two official metadata files:
    python -Bu prime/usr_adapt.py --public-data-only --parity TRAINVAL.csv VAL.csv
See https://github.com/ahaliassos/usr2/tree/e9e9c94e8d827efbb28e9a4b9d5d2d97a583b129
under Data Preparation. No TaL labels were used to estimate piece scores.
"""
import argparse
from collections import Counter
import hashlib
import json
import math
import os
from pathlib import Path
import random
import re
import time

import torch
from torch.nn import functional as F
from torch.nn.utils.rnn import pad_sequence

if __package__:
    from . import usr_eval as ev
else:
    import usr_eval as ev

OUT = Path("usr-adapt")
TRAIN = "56477326ab3d7ebcc8f02e52d70b6cd1ff51d8b652b988b5b8804ebbf83304a3"
TRAIN_MANIFEST = "3299f5d66c104ef06a431128fd2b2ef1cefee75e30278139024b1c89c63f024c"
SEED, EPOCHS, BATCH, FRAMES = 42, 5, 8, 1536
LR = 1e-5
SEARCHES = {"matched": ev.usr_beam.matched, "joint": ev.usr_beam.joint}
ZERO_SHOT = {"matched": 646, "joint": 629}
# LRS3 trainval and validation from the pinned authors' README. Exclude all
# 1,200 validation keys BEFORE computing counts or fitting the segmentation.
TRAINVAL_SHA = "0f005264968e712e81490933bf746f01d4512735f4802047ba42273448a9e062"
VAL_SHA = "7dff4594010e1b4ccdfb87c14cc7c2f62c20aa6014a3093e6d0b60fcc6254f24"
SCORE_SHA = "2cfb8890d46758d3da4c134235a162e981f530dab63a09873044f75ddcee6c4a"
PIECE_SCORES = (
    -1696, -1696, -496, -912, -1088, -1024, -1072, -1168, -1008, -1456, -1504, -1696, -1696, -1488,
    -1696, -1696, -1360, -1696, -960, -1088, -1440, -1696, -1696, -1552, -1696, -1552, -1696, -1696,
    -1696, -1600, -1040, -1600, -1696, -1600, -1696, -1696, -1696, -1696, -1488, -1696, -1696, -1056,
    -1552, -1696, -1696, -1552, -1696, -1696, -1552, -1696, -1696, -1696, -1696, -1488, -1696, -1696,
    -1696, -1696, -1040, -712, -1120, -912, -924, -933, -987, -910, -1047, -728, -914, -994,
    -828, -912, -901, -777, -960, -967, -944, -907, -816, -976, -1024, -832, -1008, -651,
    -1045, -703, -1041, -808, -788, -914, -848, -874, -1056, -601, -943, -984, -1200, -692,
    -903, -570, -933, -829, -944, -1183, -792, -624, -845, -808, -939, -899, -736, -1040,
    -960, -917, -729, -832, -811, -1004, -967, -1184, -722, -966, -1015, -1008, -794, -935,
    -960, -902, -1004, -1036, -920, -1200, -956, -912, -809, -741, -880, -575, -819, -992,
    -876, -944, -1044, -944, -1040, -825, -788, -1040, -997, -848, -975, -838, -1200, -897,
    -1024, -753, -926, -831, -886, -1024, -976, -723, -1072, -849, -1015, -1043, -760, -935,
    -881, -709, -603, -908, -879, -848, -979, -944, -611, -1043, -848, -951, -1008, -912,
    -1008, -698, -1168, -889, -1216, -1248, -1152, -835, -987, -999, -1029, -752, -992, -967,
    -920, -644, -990, -944, -1024, -921, -1040, -1151, -1184, -1057, -656, -837, -669, -827,
    -861, -938, -937, -373, -862, -993, -1120, -527, -996, -819, -1024, -786, -781, -976,
    -886, -872, -975, -912, -744, -1004, -1023, -944, -949, -907, -962, -826, -902, -880,
    -930, -798, -709, -880, -904, -1024, -792, -1008, -1088, -848, -666, -927, -631, -944,
    -1024, -1088, -1008, -1024, -1152, -1088, -1136, -1136, -502, -976, -704, -1184, -1136, -1216,
    -1104, -992, -880, -1184, -1184, -1136, -960, -1024, -1120, -1056, -1184, -976, -752, -1072,
    -1088, -1152, -1072, -896, -992, -944, -1088, -1056, -1136, -794, -512, -1136, -1008, -1040,
    -896, -1056, -992, -1152, -672, -944, -1056, -736, -960, -1072, -752, -1152, -1200, -1184,
    -1024, -899, -858, -880, -1152, -688, -1184, -1088, -800, -1024, -880, -992, -1152, -1104,
    -1136, -1136, -928, -1008, -1200, -1024, -1008, -1088, -1011, -976, -1168, -1024, -1120, -1184,
    -880, -1040, -1056, -1184, -1056, -928, -976, -1088, -1200, -1056, -1200, -928, -1040, -1104,
    -688, -832, -808, -886, -1008, -992, -992, -720, -1088, -1152, -948, -1024, -1088, -1120,
    -1072, -1184, -1152, -908, -1076, -1072, -896, -1200, -1200, -1072, -1024, -1104, -1200, -1072,
    -1216, -1248, -1120, -784, -1216, -1136, -1216, -896, -1200, -1136, -1248, -1136, -976, -1152,
    -1088, -1184, -1168, -1168, -832, -1184, -1104, -1184, -1120, -1104, -864, -1168, -1136, -1056,
    -1120, -1008, -999, -1184, -992, -1082, -1136, -1232, -960, -1200, -1088, -1184, -896, -784,
    -1152, -1184, -1168, -1136, -1088, -1056, -925, -912, -944, -1152, -944, -1152, -1120, -944,
    -1120, -1136, -704, -1104, -976, -1008, -944, -1168, -800, -1040, -960, -880, -1088, -1088,
    -1152, -844, -1008, -1152, -1168, -1152, -1072, -1136, -1232, -1104, -1104, -1184, -1072, -976,
    -1120, -1200, -944, -992, -1120, -1136, -1184, -1040, -1136, -1136, -1120, -1296, -1184, -880,
    -1024, -896, -1088, -1056, -1024, -848, -1088, -992, -1136, -1040, -1168, -1152, -1200, -1216,
    -1120, -810, -880, -1040, -960, -1216, -1024, -1040, -1152, -993, -1152, -944, -1088, -1024,
    -992, -1184, -1088, -1184, -944, -896, -1056, -1104, -1136, -1056, -656, -976, -1072, -1072,
    -992, -800, -1136, -1120, -1040, -1216, -1088, -913, -976, -1104, -1168, -1072, -1184, -816,
    -1072, -1072, -944, -1200, -1136, -800, -800, -928, -896, -1120, -944, -1120, -944, -1056,
    -1040, -1039, -1056, -928, -784, -1088, -992, -896, -1104, -992, -864, -688, -1072, -752,
    -1088, -1024, -944, -896, -912, -1024, -992, -992, -912, -1120, -896, -1008, -1056, -1216,
    -1088, -1120, -768, -992, -976, -1136, -542, -914, -768, -1168, -1056, -1136, -976, -559,
    -1184, -1152, -1152, -1072, -1200, -1136, -1200, -1104, -1184, -1024, -1120, -896, -1152, -608,
    -1104, -560, -1200, -1019, -1029, -1008, -1216, -1056, -784, -945, -1040, -1184, -1056, -1168,
    -944, -1072, -784, -1168, -912, -1056, -1120, -1008, -1120, -1184, -1104, -992, -1072, -960,
    -1184, -1136, -1120, -1056, -896, -1120, -1264, -992, -896, -1104, -768, -1216, -1136, -1136,
    -976, -944, -1120, -912, -1168, -992, -912, -1072, -912, -944, -926, -886, -1184, -976,
    -1152, -848, -1088, -960, -896, -1020, -1120, -1216, -1040, -1008, -976, -736, -896, -1168,
    -1136, -1184, -1200, -1008, -1184, -1168, -1184, -960, -1088, -1008, -1072, -1040, -880, -1120,
    -1024, -1024, -1072, -816, -1152, -896, -1088, -1024, -1114, -896, -1184, -1120, -1104, -704,
    -1024, -1008, -1056, -1136, -1152, -976, -848, -1232, -1184, -960, -896, -1008, -1152, -1104,
    -800, -1184, -720, -1104, -800, -1488, -1104, -1024, -854, -1104, -1168, -1168, -1232, -544,
    -960, -1184, -1040, -1008, -720, -1072, -752, -912, -1040, -1056, -1200, -1200, -784, -1120,
    -1152, -1136, -864, -768, -1072, -800, -1136, -896, -960, -781, -839, -1104, -912, -1184,
    -1136, -1120, -752, -1008, -1072, -1152, -1168, -1152, -960, -1184, -992, -1120, -1184, -1152,
    -1152, -992, -1040, -1184, -992, -1200, -844, -992, -1216, -1152, -1168, -1088, -1184, -992,
    -1136, -928, -1152, -1072, -1184, -880, -1040, -928, -1056, -1168, -1088, -1072, -1072, -1136,
    -1152, -1168, -1104, -1168, -960, -976, -944, -1056, -880, -1168, -720, -992, -928, -816,
    -1024, -1168, -1168, -1136, -1024, -1216, -1184, -1024, -1184, -1200, -1200, -1072, -1010, -880,
    -1120, -912, -1088, -944, -736, -931, -1136, -848, -928, -1072, -848, -1029, -960, -1072,
    -1184, -835, -1008, -794, -1088, -1056, -1152, -1040, -1024, -1040, -832, -1152, -960, -960,
    -1104, -1104, -1232, -1088, -1136, -1120, -1088, -1152, -1168, -1152, -1216, -1168, -1072, -1152,
    -640, -1072, -1088, -1184, -1152, -832, -1072, -1040, -880, -1088, -1088, -1104, -896, -1056,
    -1072, -1184, -1296, -1248, -1088, -845, -1008, -1088, -944, -976, -1024, -1088, -1024, -1024,
    -1088, -976, -1216, -1184, -1136, -1152, -1088, -1072, -1088, -878, -1104, -1088, -1200, -1216,
    -1136, -1104, -1056, -1296, -1072, -1024, -832, -1024, -896, -1120, -928, -1008, -1168, -976,
    -1024, -1088, -1072, -896, -1056, -1088, -1088, -928, -1072, -528, -464, -832, -800, -1168,
    -880, -736, -816, -656, -928, -864, -800, -1024, -1152, -656, -896, -1088, -960, -1120,
    -1008, -944, -800, -496, -960, -1024, -1024, -992, -1056, -1184, -1104, -1072, -1216, -1168,
    -1104, -992, -1104, -1200, -1200, -1024, -1024, -1008, -928, -1152, -912, -1040, -976, -1136,
    -1280, -1184, -1120, -800, -800, -960, -1040, -1024, -1104, -832, -928, -1184, -1168, -1072,
    -1152, -848, -1104, -1040, -816, -992, -1072, -656, -1072, -1072, -832, -560, -1024, -864,
    -960, -816, -672, -1136, -768, -864, -1104, -896, -1056, -1184, -832, -1040, -864, -1056,
    -848, -1104, -704, -1056, -1088, -976, -1072, -1008, -848, -1024, -880, -1184, -800, -1120,
    -1184, -1056, -1168, -992, -912, -1088, -1072, -1184, -576, -1056, -784, -1072, -1696,
)


def graph(word, ids):
    text = "▁" + word
    return [[(i, ids[text[i:j]]) for i in range(max(0, j - 13), j) if text[i:j] in ids]
            for j in range(1, len(text) + 1)]


def best(edges, scores):
    paths = [(0, ())]
    for options in edges:
        score, start, unit = max((paths[i][0] + scores[k], i, k) for i, k in options)
        paths.append((score, paths[start][1] + (unit,)))
    return paths[-1][1]


def encode_text(text, ids):
    words = re.findall(r"[A-Z0-9']+", text.upper().replace("’", "'"))
    units = [i for word in words for i in best(graph(word, ids), PIECE_SCORES)]
    if not units or not all(1 < i < len(ids)-1 for i in units):
        raise ValueError("Empty or unknown training label")
    return units


def vocabulary(tokens):
    ids = {piece: i for i, piece in enumerate(tokens)}
    if (len(tokens) != 1049 or len(ids) != len(tokens) or len(PIECE_SCORES) != len(tokens)
            or hashlib.sha256(json.dumps(PIECE_SCORES).encode()).hexdigest() != SCORE_SHA
            or (tokens[0], tokens[1], tokens[-1]) != ("<blank>", "<unk>", "<eos>")
            or max(map(len, tokens)) != 13 or encode_text("I'm quick. Anymore?", ids) !=
            [580, 2, 170, 803, 126, 294, 175, 208]):
        raise ValueError("USR tokenizer parity check failed")
    return ids


def parity(paths, tokens, ids):
    """Rebuild integer scores and check frozen segmentation on held-out IDs."""
    def manifest(path, expected):
        raw = ev.ft.public_path(path).read_bytes()
        if path.is_symlink() or hashlib.sha256(raw).hexdigest() != expected:
            raise ValueError("Wrong official LRS3 label metadata")
        return {key: tuple(map(int, labels.split())) for _, key, _, labels in
                (line.split(",") for line in raw.decode().splitlines())}

    def split(row):
        pieces = []
        for i in row:
            if tokens[i].startswith("▁"):
                pieces.append([])
            pieces[-1].append(i)
        return [("".join(tokens[i] for i in word)[1:], tuple(word)) for word in pieces]

    train = manifest(paths[0], TRAINVAL_SHA)
    held = manifest(paths[1], VAL_SHA)
    for key in held:
        del train[key]
    if (len(train), len(held)) != (30782, 1200):
        raise ValueError("Wrong metadata split")
    counts, examples = Counter(), {}
    for row in train.values():
        counts.update(row)
        for word, target in split(row):
            examples.setdefault(word, Counter())[target] += 1
    samples = [(graph(w, ids), v.most_common(1)[0][0]) for w, v in sorted(examples.items())]
    scores = [round(8*math.log((counts[i]+1)/(counts.total()+len(tokens)))) for i in range(len(tokens))]
    aggregate = [0] * len(scores)
    for _ in range(16):
        for edges, target in samples:
            guess = best(edges, scores)
            if guess != target:
                for i in target:
                    scores[i] += 1
                for i in guess:
                    scores[i] -= 1
        aggregate = [a + b for a, b in zip(aggregate, scores, strict=True)]
    if tuple(aggregate) != PIECE_SCORES:
        raise ValueError("Unexpected recovered segmenter")
    words = correct = sentences = 0
    for row in held.values():
        hits = [best(graph(word, ids), aggregate) == target for word, target in split(row)]
        words += len(hits)
        correct += sum(hits)
        sentences += all(hits)
    if (words, correct, sentences) != (13477, 13475, 1198):
        raise ValueError("Unexpected held-out segmentation")
    ev.log("tokenizer_parity", words=words, exact_words=correct, sentences=len(held), exact_sentences=sentences)


def positions(length, width, device):
    # usr_model.sinusoids uses CPU frequencies. Transfer once per batch.
    return ev.usr_model.sinusoids(torch.arange(length-1, -length, -1), width)[None].to(device)


def attention(layer, query, source, mask, relative=None):
    """Mask padded keys for every head, including decoder cross-attention."""
    q = layer.split(layer.linear_q(query))
    k, v = layer.kv(source).unbind(1)
    if relative is None:
        values = F.scaled_dot_product_attention(q, k, v, attn_mask=mask)
    else:
        p = layer.split(layer.linear_pos(relative))
        rel = (q + layer.pos_bias_v[:, None]) @ p.transpose(-1, -2)
        n = q.size(2)
        shifted = F.pad(rel, (1, 0)).flatten(2)[:, :, n:].view_as(rel)
        scores = (q + layer.pos_bias_u[:, None]) @ k.transpose(-1, -2) + shifted[..., :n]
        scores = scores.masked_fill(~mask, -torch.inf) / math.sqrt(q.size(-1))
        values = scores.float().softmax(-1) @ v
    return layer.linear_out(values.transpose(1, 2).flatten(2))


def encode(encoder, features, valid):
    """Batched equivalent of usr_model.Encoder after the frozen image network."""
    x = encoder.linear_v(features)
    _, n, width = x.shape
    x = x * math.sqrt(width)
    pos = positions(n, width, x.device)
    for layer in encoder.encoders:
        h = layer.norm_mha(x)
        x = x + layer.gamma_mha * attention(layer.self_attn, h, h, valid, pos)
        x = x + layer.gamma_ff * layer.feed_forward(layer.norm_ff(x))
    return encoder.after_norm(x)


def decode(decoder, memory, valid, inputs):
    """All teacher-forced positions in one pass, without future-label access."""
    n, width = inputs.size(1), memory.size(-1)
    pos = ev.usr_model.sinusoids(torch.arange(n), width).to(memory.device)
    hidden = decoder.embed(inputs) * math.sqrt(width) + pos
    causal = torch.ones((n, n), device=inputs.device, dtype=torch.bool).tril()
    for layer in decoder.decoders:
        h = layer.norm1(hidden)
        hidden = hidden + attention(layer.self_attn, h, h, causal)
        hidden = hidden + attention(layer.src_attn, layer.norm2(hidden), memory, valid)
        hidden = hidden + layer.feed_forward(layer.norm3(hidden))
    return decoder.out_layer_v(decoder.after_norm(hidden))


def objective(model, batch):
    frames, labels = zip(*batch)
    lengths = torch.tensor([len(x) for x in frames], device="cpu")
    counts = torch.tensor([len(y) for y in labels], device="cpu")
    x = pad_sequence(frames, batch_first=True)
    valid = (torch.arange(x.size(1), device=x.device)[None] < lengths.to(x.device)[:, None])[:, None, None, :]
    memory = encode(model.encoder, x, valid)
    eos = model.decoder.embed[0].num_embeddings - 1
    marker = labels[0].new_tensor([eos])
    inputs = pad_sequence([torch.cat((marker, y)) for y in labels], batch_first=True, padding_value=eos)
    targets = pad_sequence([torch.cat((y, marker)) for y in labels], batch_first=True, padding_value=-1)
    logits = decode(model.decoder, memory, valid, inputs)
    ctc = model.ctc_v.ctc_lo(memory)
    with torch.autocast(x.device.type, enabled=False):
        ctc = F.ctc_loss(ctc.float().log_softmax(-1).transpose(0, 1).contiguous(),
                         torch.cat(labels), lengths, counts, blank=0, reduction="none")
        att = F.cross_entropy(logits.float().transpose(1, 2), targets, ignore_index=-1,
                              reduction="none", label_smoothing=.1).sum(-1)
        return ((.9 * att + .1 * ctc) / counts.to(x.device)).mean()


def train_rows(ids):
    root = Path("train")
    manifest = ev.ft.public_path(root) / "manifest.json"
    if (root.is_symlink() or manifest.is_symlink()
            or hashlib.sha256(manifest.read_bytes()).hexdigest() != TRAIN_MANIFEST):
        raise ValueError("Wrong TaL training manifest")
    clips, digest = ev.read_inputs(root, None)
    if digest != TRAIN or len(clips) != 555:
        raise ValueError("Wrong TaL training cohort")
    rows = []
    for path, sha, text in clips:
        n = path.stat().st_size // (88*88)
        labels = torch.tensor(encode_text(text, ids))
        if len(labels) + int((labels[1:] == labels[:-1]).sum()) > n:
            raise ValueError("Unalignable USR training label")
        rows.append((n, path, sha, labels))
    return sorted(rows, key=lambda item: item[0])


def groups(items):
    """Bound padded frame count, including short final batches."""
    batch = []
    for item in items:
        if batch and (len(batch) >= BATCH or (len(batch)+1)*item[0] > FRAMES):
            yield batch
            batch = []
        batch.append(item)
    if batch:
        yield batch


@torch.no_grad()
def cache(model, rows, device, deadline):
    records = []
    started = time.monotonic()
    for index, batch in enumerate(groups(rows), 1):
        if time.monotonic() >= deadline:
            raise TimeoutError("Incomplete USR frontend cache")
        pixels = []
        for n, path, sha, _ in batch:
            raw = path.read_bytes()
            if hashlib.sha256(raw).digest() != sha:
                raise ValueError("Changed training pixels")
            pixels.append(ev.visual_input(raw, device)[0])
        # Normalized zero padding matches the initial temporal convolution on
        # each clip. All remaining frontend layers act on individual frames.
        x = pad_sequence(pixels, batch_first=True)
        with torch.autocast(device.type, dtype=torch.bfloat16, enabled=device.type == "cuda"):
            clean = model.encoder.frontend_v(x)
            mirror = model.encoder.frontend_v(x.flip(-1))
        for i, (n, _, _, y) in enumerate(batch):
            records.append((n, (clean[i, :n].clone(), y.to(device), mirror[i, :n].clone())))
        if index % 20 == 0:
            ev.log("cache", clips=len(records), seconds=round(time.monotonic()-started, 2))
    return records


def configure(model):
    model.eval().requires_grad_(False)
    for module in (model.encoder.linear_v, model.encoder.encoders, model.encoder.after_norm):
        module.requires_grad_(True)
    return {k: p for k, p in model.named_parameters() if p.requires_grad}


def fit(model, rows, deadline, *, curriculum=None):
    params = configure(model)
    device = model.encoder.linear_v.weight.device
    started = time.monotonic()
    records = cache(model, rows, device, deadline)
    optimizer = torch.optim.AdamW(params.values(), lr=LR, fused=device.type == "cuda")
    order, views = random.Random(SEED), random.Random(SEED + 1)
    batches = list(groups(records))
    plan = curriculum(records) if curriculum else [batches] * EPOCHS
    steps, total_steps = 0, sum(map(len, plan))
    ev.log("ready", clips=len(rows), updates=total_steps, parameters=sum(p.numel() for p in params.values()),
           tokens=sum(len(row[-1]) for row in rows), cache_seconds=round(time.monotonic()-started, 2))
    training_start = time.monotonic()
    for epoch, batches in enumerate(plan, 1):
        order.shuffle(batches)
        total = seen = 0
        for group in batches:
            if time.monotonic() >= deadline:
                raise TimeoutError("Incomplete USR fit")
            batch = [ev.ft.augmented_record(record, views) for _, record in group]
            # Warm up for the first 10% of updates, then cosine decay to 10%.
            progress = (steps+1)/total_steps
            scale = progress/.1 if progress < .1 else .55 + .45*math.cos(math.pi*(progress-.1)/.9)
            optimizer.param_groups[0]["lr"] = LR * scale
            optimizer.zero_grad(set_to_none=True)
            with torch.autocast(device.type, dtype=torch.bfloat16, enabled=device.type == "cuda"):
                loss = objective(model, batch)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(params.values(), 1., error_if_nonfinite=True)
            optimizer.step()
            total += loss.item()*len(batch)
            seen += len(batch)
            steps += 1
            if steps == 1 or steps % 10 == 0:
                elapsed = time.monotonic()-training_start
                memory = {}
                if device.type == "cuda":
                    memory = dict(peak_gb=round(torch.cuda.max_memory_allocated(device)/1e9, 3),
                                  reserved_gb=round(torch.cuda.max_memory_reserved(device)/1e9, 3))
                ev.log("train", epoch=epoch, updates=steps, total_updates=total_steps,
                       seconds=round(time.monotonic()-started, 2), loss=total/seen,
                       epoch_seconds_estimate=round(elapsed*len(batches)/steps, 2),
                       remaining_seconds_estimate=round(elapsed*(total_steps-steps)/steps, 2),
                       **memory)
        if seen != sum(map(len, batches)):
            raise ValueError("Incomplete epoch")
        ev.log("epoch", epoch=epoch, updates=steps, clips=seen, loss=total/seen,
               seconds=round(time.monotonic()-started, 2))
    optimizer.zero_grad(set_to_none=True)
    model.requires_grad_(False)
    return params, steps


@torch.inference_mode()
def evaluate(model, tokens, split):
    clips, digest = ev.read_inputs(Path(split), None)
    if (digest, len(clips)) != ev.SPLITS[split][:2]:
        raise ValueError("Unexpected evaluation cohort")
    device = model.encoder.linear_v.weight.device
    scores = ev.score(clips, lambda raw: ev.predict(raw, model, tokens, SEARCHES, device))
    if scores.keys() != SEARCHES.keys():
        raise ValueError("Missing USR search")
    for name, row in scores.items():
        row.update(ev.comparison(split, row))
        if split == "dev":
            row["delta_vs_zero_shot_errors"] = row["errors"] - ZERO_SHOT[name]
        ev.log("score", split=split, search=name, **row)
    return scores


def qualifies(scores):
    if set(scores) != set(SEARCHES) or any(
            (v["clips"], v["words"]) != (97, 761) or type(v["errors"]) is not int or v["errors"] < 0
            or type(v["exact"]) is not int or not 0 <= v["exact"] <= 97 for v in scores.values()):
        raise ValueError("Incomplete USR development results")
    primary = scores["matched"]
    return primary["errors"] < 435 and primary["exact"] >= 5


def write(name, payload):
    with ev.ft.atomic_writer(OUT / name) as stream:
        if name.endswith(".pt"):
            torch.save(payload, stream)
        else:
            stream.write(json.dumps(payload, allow_nan=False, indent=2).encode())


def trial(model, tokens, rows, automatic, seconds):
    OUT.mkdir(mode=0o700)
    started = time.monotonic()
    recipe = dict(sha256=ev.HUGE[2], vocabulary=ev.VOCAB[2], tokenizer=SCORE_SHA, train=TRAIN,
                  train_clips=len(rows), epochs=EPOCHS, batch_size=BATCH, frames=FRAMES, seed=SEED,
                  peak_lr=LR, ctc_weight=.1, beam=ev.usr_beam.WIDTH, primary="matched")
    try:
        params, steps = fit(model, rows, started+seconds)
    except TimeoutError:
        write("decision.json", dict(recipe=recipe, winner=None, reason="training_timeout"))
        ev.log("timeout", seconds=seconds)
        return
    dev = evaluate(model, tokens, "dev")
    winner = "usr_huge" if qualifies(dev) else None
    digest = None
    if winner:
        write("encoder.pt", dict(recipe=recipe, updates=steps, weights={k: p.detach().cpu() for k,p in params.items()}))
        with (OUT / "encoder.pt").open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
    report = dict(recipe=recipe, updates=steps, dev=ev.SPLITS["dev"][0], scores=dev, winner=winner,
                  reason="passed_matched" if winner else "failed_matched", encoder_sha256=digest)
    write("decision.json", report)
    ev.log("decision", **report, seconds=round(time.monotonic()-started, 2))
    if winner and automatic:
        test = evaluate(model, tokens, "test")
        write("regression.json", dict(test=ev.SPLITS["test"][0], encoder_sha256=digest, scores=test))
        ev.log("regression", scores=test)


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.add_argument("--max-seconds", type=int, default=540, help="Training cap, including caching")
    options = cli.add_mutually_exclusive_group()
    options.add_argument("--regression", action="store_true", help="Score test only on a dev win")
    options.add_argument("--parity", type=Path, nargs=2, metavar=("TRAINVAL", "VAL"))
    args = cli.parse_args()
    if args.max_seconds <= 0:
        cli.error("Set a positive training cap")
    os.umask(0o077)
    tokens = ev.token_list(ev.obtain(Path("usr-vocab.txt"), ev.VOCAB, False))
    ids = vocabulary(tokens)
    if args.parity:
        parity(args.parity, tokens, ids)
        return
    if not torch.cuda.is_available() or not torch.cuda.is_bf16_supported():
        cli.error("Expected a BF16-capable CUDA GPU")
    if ev.ft.public_path(OUT).exists() or OUT.is_symlink():
        cli.error("Choose a fresh workspace without usr-adapt/")
    torch.set_num_threads(1)
    torch.manual_seed(SEED)
    torch.backends.cuda.matmul.allow_tf32 = False
    torch.backends.cudnn.allow_tf32 = False
    rows = train_rows(ids)
    checkpoint = ev.obtain(Path("usr-huge.pth"), ev.HUGE, False)
    model = ev.usr_model.load_verified(checkpoint, "cuda")
    trial(model, tokens, rows, args.regression, args.max_seconds)


if __name__ == "__main__":
    main()
