"""Fixed six-wide comparison of the local search and USR 2.0's joint search."""
from types import SimpleNamespace

import torch
from torch.nn import functional as F

if __package__:
    from .attention_eval import candidates
else:
    from attention_eval import candidates


WIDTH = 6


def matched(step, memory, ctc):
    """Use attention_eval.py's actual candidate generator and sequence CTC ranking."""
    eos = ctc.size(-1) - 1

    def forward_one_step(ids, causal, encoded, mask, cache):
        # The single clip has no padding. The incremental decoder only sees the prefix.
        return step(ids, cache)

    video = SimpleNamespace(sos=eos, eos=eos, blank=0,
                            decoder=SimpleNamespace(forward_one_step=forward_one_step))
    valid = torch.ones((1, 1, len(ctc)), dtype=torch.bool, device=memory.device)
    ids, attention = candidates(video, memory, valid, WIDTH)
    active = ids.ne(eos)
    costs = F.ctc_loss(ctc[:, None, :].expand(-1, WIDTH, -1).contiguous(), ids[active],
                       torch.full((WIDTH,), len(ctc)), active.sum(1).cpu(), reduction="none")
    ranking = .9 * attention[0] - .1 * costs
    order = ranking.argsort(descending=True)
    return [(score, seq) for score, seq in zip(ranking[order].tolist(), ids[order].tolist(), strict=True)]


def advance(enter, emission, blank_sum):
    """CTC forward probabilities for each surviving extended prefix.

    enter[t] = log probability of *first* reaching the prefix at frame t.
    For an arrival at s <= t, staying on this token adds cumulative emission
    scores E[t] - E[s]. Sum over s, then do the same for a trailing blank run.
    Use float64 for the differences of long cumulative sums. Column zero of
    the returned arrays represents the time before the first video frame.
    """
    token_sum = emission.cumsum(-1)
    nonblank = token_sum + torch.logcumsumexp(enter - token_sum, -1)
    prior = torch.logcumsumexp(nonblank - blank_sum, -1)
    blank = blank_sum + F.pad(prior[:, :-1], (1, 0), value=-torch.inf)
    return (F.pad(torch.logaddexp(nonblank, blank), (1, 0), value=-torch.inf),
            F.pad(blank, (1, 0), value=-torch.inf))


def joint(step, memory, ctc):
    """USR BatchBeamSearch at width 6, decoder pre-beam 9 and maxlenratio 1.

    Keep CTC prefix state on CPU and the decoder's key/value cache on device.
    A completed hypothesis leaves the active beam. EOS always gets its exact
    CTC score, even when missing from the decoder pre-beam.
    """
    frames, vocab = ctc.shape
    eos = vocab - 1
    logp = ctc.cpu().T.double().contiguous()
    blank_sum = logp[0].cumsum(-1)
    total = blank = F.pad(blank_sum, (1, 0))[None]
    ids = torch.tensor([[eos]])
    previous = scores = torch.zeros(1)
    cache = None
    ended = []
    for i in range(frames):
        attention, cache = step(ids.to(memory.device), cache)
        attention = attention.cpu()
        shortlist = attention.topk(min(int(WIDTH * 1.5), vocab), dim=-1).indices
        # Adjacent identical labels require at least one intervening blank.
        repeat = shortlist == ids[:, -1:]
        start = torch.where(repeat[:, :, None], blank[:, None, :-1], total[:, None, :-1])
        enter = start + logp[shortlist]
        prefix = torch.full_like(attention, -torch.inf)
        prefix.scatter_(1, shortlist, enter.logsumexp(-1).float())
        prefix[:, 0] = -torch.inf
        prefix[:, eos] = total[:, -1].float()
        ranked = .9 * attention + .1 * (prefix - previous[:, None]) + scores[:, None]
        scores, top = ranked.flatten().topk(WIDTH)
        parent, token = top // vocab, top % vocab
        paths = torch.cat((ids[parent], token[:, None]), 1)
        done = token.eq(eos) | (i == frames - 1)
        for k in torch.where(done & scores.isfinite())[0].tolist():
            ended.append((scores[k].item(), paths[k, 1:].tolist()))
        ended.sort(key=lambda entry: entry[0], reverse=True)
        live = (~done) & scores.isfinite()
        # Every extension has nonpositive log probability. Once three finished
        # paths outrank the best live prefix, further steps cannot change them.
        if not live.any() or (len(ended) >= 3 and scores[live][0] < ended[2][0] - 1e-4):
            break
        parent, token = parent[live], token[live]
        ids, scores = paths[live], scores[live]
        previous = prefix[parent, token]
        selection = (shortlist[parent] == token[:, None]).long().argmax(1)
        total, blank = advance(enter[parent, selection], logp[token], blank_sum)
        keep = parent.to(memory.device)
        cache = [item.index_select(0, keep) for item in cache]
    return ended[:3]
