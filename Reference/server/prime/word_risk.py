"""Minimum word error training on short lists of CTC transcripts.

Only search and word edit distance are detached. The CTC forward algorithm
sums all alignments of each unique transcript and gradients move probability
toward the less erroneous sequences. No evaluation examples enter this loss.
"""
from itertools import groupby
import re

import torch
import torch.nn.functional as F


def decode_words(ids, tokens):
    text = "".join(tokens[i] for i in ids if not tokens[i].startswith("<"))
    return re.findall(r"\w+", text.replace("▁", " ").casefold())


def distance(a, b):
    row = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        prev, row = row, [i]
        for j, y in enumerate(b, 1):
            row.append(min(row[-1] + 1, prev[j] + 1, prev[j-1] + (x != y)))
    return row[-1]


def alternatives(paths, uncertain, reference, limit=6):
    """Collapse the greedy path and alternatives at low-margin positions."""
    best = [v[0] for v in paths]
    result = {tuple(reference): None}
    for pos in [None, *uncertain]:
        route = best.copy()
        if pos is not None:
            route[pos] = paths[pos][1]
        result[tuple(k for k, _ in groupby(route) if k != 0)] = None
        if len(result) == limit:
            break
    return list(result)


def expected_wer(logits, labels, lengths, tokens, temperature=2.0):
    """Batch mean of sentence WER under the restricted CTC posterior."""
    with torch.no_grad():
        values, paths = logits.detach().topk(2, dim=-1)
        margins = values[..., 0] - values[..., 1]
        padding = torch.arange(logits.size(1), device=logits.device)[None] >= lengths.to(logits.device)[:, None]
        uncertain = margins.masked_fill(padding, float("inf")).argsort(dim=1)[:, :16].tolist()
        refs = torch.nn.utils.rnn.pad_sequence(labels, batch_first=True, padding_value=-1).tolist()
        rows, batch_ids, costs, sizes = [], [], [], []
        for i, (path, n) in enumerate(zip(paths.tolist(), lengths.tolist(), strict=True)):
            ref = [k for k in refs[i] if k >= 0]
            words = decode_words(ref, tokens)
            candidates = alternatives(path[:n], [p for p in uncertain[i] if p < n], ref)
            sizes.append(len(candidates))
            for seq in candidates:
                rows.append(seq)
                batch_ids.append(i)
                costs.append(distance(words, decode_words(seq, tokens)) / max(1, len(words)))

    # All candidates for a clip span the same frames. Dropping unused symbols
    # changes every log likelihood for that clip by the same additive constant,
    # which cancels in the posterior below. Avoid 6 copies of the 5k-way logits.
    vocab = sorted({0}.union(*rows))
    to_index = {k:i for i,k in enumerate(vocab)}
    device = logits.device
    selected = logits.index_select(-1, torch.tensor(vocab, device=device)).float()
    probabilities = selected.log_softmax(-1).index_select(0, torch.tensor(batch_ids, device=device))
    targets = torch.tensor([to_index[k] for row in rows for k in row], dtype=torch.long, device=device)
    nll = F.ctc_loss(probabilities.transpose(0, 1).contiguous(), targets, lengths[batch_ids],
                     torch.tensor([len(r) for r in rows]), reduction="none")
    scores = torch.nn.utils.rnn.pad_sequence((-nll / temperature).split(sizes),
                                             batch_first=True, padding_value=-torch.inf)
    penalties = torch.nn.utils.rnn.pad_sequence(nll.new_tensor(costs).split(sizes), batch_first=True)
    return (scores.softmax(-1) * penalties).sum(-1).mean()
