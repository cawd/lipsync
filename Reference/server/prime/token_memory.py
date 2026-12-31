r"""Blinded public subword retrieval diagnostic on the fixed unique24 reader.

On lowshot_advance's GPU worker, after extracting reserve/ and optionally
continued-blind/ (omit --extra to run just the 200 reserve checks):

    python -Bu prime/token_memory.py --public-data-only predict --extra

Return only token-memory-predictions.json to the local machine. No support
vectors, labels, frames or parameters are written. For local scoring:

    python -B prime/token_memory.py --public-data-only score \
        --reserve /tmp/ls5k/reserve --predictions token-memory-predictions.json \
        --continued /tmp/ls5k/frontier/conversation-mix/continued \
        --control session-predictions.json

Omit --continued without --extra. The optional --control checks every ordered
candidate against the original unique24_raw predictions before reading answers.
This is one speaker, reused sessions, fixed parameters and no model selection.

Alignment is support-only. Each occurrence contributes one posterior-weighted
encoder vector. At query time the only extra signal is one nearest neighbor
per frame. A capped bonus for a visually plausible label enters the existing
CTC rescore. All three arms share the same six decoder paths. No second
decoder, stored phrases, prefix hints, outside model or online learning.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import time
from typing import NamedTuple

import torch
import torch.nn.functional as F
from torch.nn.utils.rnn import pad_sequence

if __package__:
    from . import lowshot_advance as low
else:
    import lowshot_advance as low

session, few, ft, require = low.session, low.few, low.ft, low.require
beam, paired = session.fusion.beam, session.paired
ARMS = ("projection", "memory", "shuffled")
CONTRASTS = (("memory", "projection"), ("shuffled", "projection"), ("memory", "shuffled"))
MAX_BONUS, TOP, MIN_P = 1.5, 8, .01
MIN_SIM, SIM_RAMP, CONFIDENT, UNCERTAIN = .15, .15, .95, .50
SHUFFLE_SEED, EPS = 43, 1e-4


def protocol(extra):
    original = low.protocol(extra)
    common = ("index_sha256", "support_sha256", "base_sha256", "prior_sha256", "extra_inventory_sha256",
              "beam", "batch", "rank", "lr", "passes", "seed", "updates_per_fit", "crop", "speakers")
    return dict(version=1, arms=list(ARMS), reader="unique24_raw", search="same_six_ctc_rescore",
                alignment="ctc_posterior", threshold="median_cross_clip_different_label_max",
                min_similarity=MIN_SIM, similarity_ramp=SIM_RAMP, max_logit_bonus=MAX_BONUS,
                top_nonblank=TOP, min_token_probability=MIN_P, confident=CONFIDENT, uncertain=UNCERTAIN,
                shuffle_seed=SHUFFLE_SEED, score_epsilon=EPS, **{k: original[k] for k in common})


def align(logp, target, blank=0):
    """Posterior [frames, occurrences] from the blank-interleaved CTC graph.

    The forward sum includes the current emission. The backward sum excludes
    it. Each repeated adjacent token must pass through a separating blank.
    Only the small target lattice moves to CPU, never the full vocabulary.
    """
    require(logp.ndim == 2 and target.ndim == 1 and target.dtype == torch.long
            and len(target) and 0 <= blank < logp.size(1), "Expected token labels and frame scores")
    y = target.cpu()
    require(((y >= 0) & (y < logp.size(1)) & (y != blank)).all()
            and len(y) + int((y[1:] == y[:-1]).sum()) <= len(logp), "Invalid CTC support target")
    states = y.new_full((2*len(y)+1,), blank)
    states[1::2] = y
    e = logp.index_select(1, states.to(logp.device)).cpu().double()
    skip = (states[2:] != blank) & (states[2:] != states[:-2])
    forward = torch.full_like(e, -torch.inf)
    forward[0, :2] = e[0, :2]
    for t in range(1, len(e)):
        prev = forward[t-1]
        step = torch.logaddexp(prev, F.pad(prev[:-1], (1, 0), value=-torch.inf))
        jump = F.pad(prev[:-2].masked_fill(~skip, -torch.inf), (2, 0), value=-torch.inf)
        forward[t] = e[t] + torch.logaddexp(step, jump)
    total = forward[-1, -2:].logsumexp(0)
    require(torch.isfinite(total), "No finite forced alignment")
    backward = torch.full_like(e, -torch.inf)
    backward[-1, -2:] = 0.
    for t in reversed(range(len(e)-1)):
        nxt = backward[t+1] + e[t+1]
        step = torch.logaddexp(nxt, F.pad(nxt[1:], (0, 1), value=-torch.inf))
        jump = F.pad(nxt[2:].masked_fill(~skip, -torch.inf), (0, 2), value=-torch.inf)
        backward[t] = torch.logaddexp(step, jump)
    posterior = (forward[:, 1::2] + backward[:, 1::2] - total).exp()
    require(posterior.isfinite().all() and (posterior.sum(0) >= 1-1e-6).all(), "Bad CTC posterior")
    return posterior.clamp_max(1).to(device=logp.device, dtype=torch.float32)


def pool(states, logp, target):
    require(len(states) == len(logp), "Unaligned support features")
    occupancy = align(logp, target)
    weights = occupancy / occupancy.sum(0)
    keys = weights.T @ states.float()
    # Diffuse timing or a label forced against strong contrary evidence both
    # attenuate its influence. Long confident runs are not penalized.
    evidence = (weights * logp.index_select(1, target).exp()).sum(0)
    quality = (occupancy.amax(0) * evidence).clamp(0, 1).sqrt()
    return keys, quality


class Bank(NamedTuple):
    center: torch.Tensor
    keys: torch.Tensor
    quality: torch.Tensor
    labels: torch.Tensor
    shuffled: torch.Tensor
    threshold: torch.Tensor


def make_bank(points, labels, quality, sources, eos):
    """Use other support clips only to estimate typical wrong-token matches."""
    require(points.ndim == 2 and labels.shape == quality.shape == sources.shape == (len(points),)
            and labels.dtype == torch.long and points.isfinite().all()
            and ((quality >= 0) & (quality <= 1)).all(), "Invalid support memory")
    keep = (labels > 1) & (labels < eos)
    x, y, q, src = (t[keep] for t in (points, labels, quality, sources))
    require(len(x) >= 2 and src.unique().numel() >= 2, "Need multiple labeled support clips")
    center = x.mean(0)
    keys = F.normalize(x-center, dim=-1)
    other = src[:, None].ne(src) & y[:, None].ne(y)
    scores = (keys @ keys.T).masked_fill(~other, -torch.inf).amax(1)
    require(scores.isfinite().all(), "No cross-clip negative matches")
    threshold = scores.median().clamp_min(MIN_SIM)
    # Preserve the label histogram, keys and reliability. Break only the
    # association between visual states and labels, once before any query.
    perm = torch.randperm(len(y), generator=torch.Generator().manual_seed(SHUFFLE_SEED))
    return Bank(center, keys, q, y, y.index_select(0, perm.to(y.device)), threshold)


def encode(video, frames, projection):
    """Match few.predict's per-row projection and attention_eval.read's mask."""
    sizes = torch.tensor([len(x) for x in frames], dtype=torch.long, device="cpu")
    x = pad_sequence(frames, batch_first=True)
    mask = (torch.arange(x.size(1), device=x.device)[None] < sizes.to(x.device)[:, None])[:, None, :]
    projections = torch.stack([projection] * len(x))

    def project(layer, args, _result):
        value = args[0].bmm(projections.transpose(1, 2))
        return value if layer.bias is None else value + layer.bias

    handle = video.proj_encoder.register_forward_hook(project)
    try:
        encoded = ft.encode(video, x, mask)
    finally:
        handle.remove()
    return encoded, mask, sizes


@torch.inference_mode()
def build(model, projection, clips, support):
    samples = session.support(support)["unique24"]
    points, tokens, reliability, sources = [], [], [], []
    for i in range(0, len(samples), session.fusion.BATCH):
        rows = samples[i:i+session.fusion.BATCH]
        frames = [clips[r["path"]] for r in rows]
        encoded, _, _ = encode(model.video, frames, projection)
        logp = model.video.ctc.ctc_lo(encoded).float().log_softmax(-1)
        for j, (row, features) in enumerate(zip(rows, frames, strict=True)):
            target = model.labels(row["reference"]).to(encoded.device)
            keys, weights = pool(encoded[j, :len(features)], logp[j, :len(features)], target)
            points.append(keys)
            reliability.append(weights)
            tokens.append(target)
            sources.append(torch.full_like(target, i+j))
    return make_bank(torch.cat(points), torch.cat(tokens), torch.cat(reliability),
                     torch.cat(sources), model.video.eos)


def retrieve(encoded, valid, logp, bank):
    """One matrix product and nearest visual key per query frame."""
    query = F.normalize(encoded.float() - bank.center, dim=-1)
    similarity, neighbor = (query @ bank.keys.T).max(-1)
    strength = ((similarity-bank.threshold) / SIM_RAMP).clamp(0, 1)
    # Fade to zero when either blank or a visual token is already confident.
    uncertainty = ((CONFIDENT-logp.amax(-1).exp()) / (CONFIDENT-UNCERTAIN)).clamp(0, 1)
    bonus = MAX_BONUS * bank.quality[neighbor] * strength * uncertainty
    bonus = bonus.masked_fill(~valid, 0.)
    top = logp[..., 2:-1].topk(min(TOP, logp.size(-1)-3), dim=-1).indices + 2
    for name, labels in (("memory", bank.labels), ("shuffled", bank.shuffled)):
        ids = labels[neighbor].unsqueeze(-1)
        prob = logp.gather(-1, ids).squeeze(-1).exp()
        active = (top == ids).any(-1) & (prob >= MIN_P)
        value = bonus.masked_fill(~active, 0.)
        # Exact log-normalizer for one additive logit offset. At zero this
        # preserves the original log probabilities bit for bit.
        norm = torch.log1p(prob * value.expm1())
        adjusted = logp.scatter_add(-1, ids, value.unsqueeze(-1)) - norm.unsqueeze(-1)
        yield name, adjusted, value, norm


def render(model, paths, scores):
    order = scores.argsort(descending=True, dim=1)
    batches = paths[torch.arange(len(paths), device=paths.device)[:, None], order].tolist()
    outputs = []
    for batch in batches:
        texts = ["".join(model.tokens[i] for i in path if 0 < i < model.video.eos)
                 .replace("▁", " ").strip() for path in batch]
        outputs.append(list(dict.fromkeys(texts))[:3])
    return outputs


def changes(base, adjusted, value, norm, before, after):
    # A per-frame normalizer shifts every path equally. Also count changes
    # after removing that shift, and changes in RELATIVE scores among paths.
    finite = torch.isfinite(base)
    require(finite.any(1).all() and torch.equal(finite, torch.isfinite(adjusted)), "Invalid CTC ranking")
    delta = (adjusted-base).masked_fill(~finite, 0.)
    evidence = (delta + .1 * norm.sum(1, keepdim=True)).masked_fill(~finite, 0.)
    gap = delta.masked_fill(~finite, -torch.inf).amax(1) - delta.masked_fill(~finite, torch.inf).amin(1)
    return Counter(bonus_frames=int((value > 0).sum()), bonus_clips=int((value > 0).any(1).sum()),
                   bonus_sum=float(value.double().sum()),
                   score_changed_clips=int((delta.abs().amax(1) > EPS).sum()),
                   evidence_changed_clips=int((evidence.abs().amax(1) > EPS).sum()),
                   margin_changed_clips=int((gap > EPS).sum()),
                   top3_changed_clips=sum(x != y for x, y in zip(before, after, strict=True)),
                   winner_changed_clips=sum(x[0] != y[0] for x, y in zip(before, after, strict=True)))


def read_batch(model, frames, projection, bank):
    """One encoder and one width-six attention search, identical path set."""
    video, width = model.video, session.fusion.WIDTH
    encoded, mask, sizes = encode(video, frames, projection)
    ids, attention = beam.candidates(video, encoded, mask, width)
    active = ids.ne(video.eos)
    lengths = active.sum(1).cpu()
    logp = video.ctc.ctc_lo(encoded).float().log_softmax(-1)
    paths = ids.view(len(encoded), width, -1)

    def rank(probabilities):
        expanded = probabilities.repeat_interleave(width, 0)
        cost = F.ctc_loss(expanded.transpose(0, 1).contiguous(), ids[active],
                          sizes.repeat_interleave(width), lengths, blank=video.blank, reduction="none")
        return .9 * attention - .1 * cost.reshape_as(attention)

    base = rank(logp)
    outputs, diagnostics = {"projection": render(model, paths, base)}, {}
    for name, edited, value, norm in retrieve(encoded, mask[:, 0], logp, bank):
        scores = rank(edited)
        outputs[name] = render(model, paths, scores)
        diagnostics[name] = changes(base, scores, value, norm, outputs["projection"], outputs[name])
    return outputs, diagnostics


@torch.inference_mode()
def decode(model, held, projection, bank):
    require(len(held) in (200, 300) and all(r["role"] == "check" and "reference" not in r for r in held),
            "Expected only blinded checks")
    active = sorted((r for r in held if r["path"]), key=lambda r: r["frames"])
    clips = few.features(model, active)
    outputs = {arm: {} for arm in ARMS}
    totals = {arm: Counter() for arm in ARMS[1:]}
    for i in range(0, len(active), session.fusion.BATCH):
        rows = active[i:i+session.fusion.BATCH]
        batch, counts = read_batch(model, [clips[r["path"]] for r in rows], projection, bank)
        for name, paths in batch.items():
            outputs[name].update({r["id"]: h for r, h in zip(rows, paths, strict=True)})
        for name, stats in counts.items():
            totals[name].update(stats)
    predictions = {name: [answers[r["id"]] if r["path"] else [""] for r in held]
                   for name, answers in outputs.items()}
    session.validate(predictions, held, keys=ARMS)
    info = dict(clips=len(held), tracked=len(active), frames=sum(r["frames"] for r in active), **totals)
    return predictions, info


def predict(extra):
    require(torch.cuda.is_available(), "Use the public CUDA worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    support, held = low.reserve()
    later = low.blind_extra(support + held) if extra else None
    model = session.fusion.visual_model()
    rows = session.support(support)["unique24"]
    initial = model.video.proj_encoder.weight.detach().clone()
    clips = few.features(model, rows)
    projection = few.learn(model, clips, rows)
    require(projection.shape == initial.shape and torch.isfinite(projection).all()
            and torch.equal(initial, model.video.proj_encoder.weight)
            and not model.video.proj_encoder._forward_hooks, "Changed base or invalid projection")
    bank = build(model, projection, clips, support)
    summary = dict(occurrences=len(bank.keys), distinct_tokens=len(bank.labels.unique()),
                   mean_reliability=float(bank.quality.mean()), cosine_threshold=float(bank.threshold),
                   shuffled_same_token=int((bank.labels == bank.shuffled).sum()),
                   fp16_key_bytes=2*bank.keys.numel())
    print("Frozen support", json.dumps(summary), flush=True)
    packet = dict(protocol=protocol(extra), bank=summary, diagnostics={})
    for name, cohort in (("predictions", held), ("extra", later)):
        if cohort is None:
            continue
        start = time.monotonic()
        packet[name], info = decode(model, cohort, projection, bank)
        packet["diagnostics"][name] = info
        print(name, json.dumps(info), "seconds", round(time.monotonic()-start, 2), flush=True)
    return packet


def extra_score(folder, outputs):
    rows = low.extra_rows(folder)
    session.validate(outputs, rows, keys=ARMS)
    labels = session.read(folder / "manifest.json", low.MANIFEST)[-300:]
    require([r["id"] for r in labels] == [r["id"] for r in rows], "Additional cohort order changed")
    refs = [r["reference"] for r in labels]
    counts = [len(beam.ev.words(ref)) for ref in refs]
    require(all(5 <= n <= 10 for n in counts), "Unexpected additional phrase lengths")

    def summarize(indices):
        results, costs, comparisons = {}, {}, {}
        for name in ARMS:
            results[name], costs[name] = paired.metrics([refs[i] for i in indices],
                                                       [outputs[name][i] for i in indices])
        for after, before in CONTRASTS:
            change = paired.compare([rows[i]["session"] for i in indices], [counts[i] for i in indices],
                                    costs[before], costs[after])
            for key in ("improved", "hurt"):
                change["sessions_" + key] = change.pop("speakers_" + key)
            comparisons[after+"_vs_"+before] = change
        return dict(scores=results, comparisons=comparisons)

    return dict(all=summarize(range(300)), short=summarize([i for i, n in enumerate(counts) if n <= 8]))


def validate_stats(packet, held, continued):
    """Only bounded numeric diagnostics enter the local aggregate report."""
    bank = packet["bank"]
    require(set(bank) == {"occurrences", "distinct_tokens", "mean_reliability", "cosine_threshold",
                          "shuffled_same_token", "fp16_key_bytes"}
            and all(type(v) in (int, float) and math.isfinite(v) for v in bank.values())
            and 2 <= bank["distinct_tokens"] <= bank["occurrences"]
            and 0 <= bank["mean_reliability"] <= 1 and MIN_SIM <= bank["cosine_threshold"] <= 1.00001
            and 0 <= bank["shuffled_same_token"] <= bank["occurrences"]
            and bank["fp16_key_bytes"] == 2*768*bank["occurrences"], "Invalid memory statistics")
    cohorts = {"predictions": held}
    if continued:
        cohorts["extra"] = low.extra_rows(continued)
    require(set(packet["diagnostics"]) == set(cohorts), "Unexpected diagnostics cohort")
    fields = {"bonus_clips", "score_changed_clips", "evidence_changed_clips",
              "margin_changed_clips", "top3_changed_clips", "winner_changed_clips"}
    for key, rows in cohorts.items():
        preds, info = packet[key], packet["diagnostics"][key]
        session.validate(preds, rows, keys=ARMS)
        tracked = sum(bool(r["path"]) for r in rows)
        frames = sum(r["frames"] for r in rows if r["path"])
        require(set(info) == {"clips", "tracked", "frames", *ARMS[1:]}
                and (info["clips"], info["tracked"], info["frames"]) == (len(rows), tracked, frames),
                "Unmatched query statistics")
        for name in ARMS[1:]:
            stats = info[name]
            require(set(stats) == fields | {"bonus_frames", "bonus_sum"}
                    and all(type(stats[k]) is int and 0 <= stats[k] <= tracked for k in fields)
                    and type(stats["bonus_frames"]) is int and stats["bonus_clips"] <= stats["bonus_frames"] <= frames
                    and type(stats["bonus_sum"]) in (int, float)
                    and 0 <= stats["bonus_sum"] <= MAX_BONUS*stats["bonus_frames"],
                    "Invalid score-change statistics")
            pairs = list(zip(preds["projection"], preds[name], strict=True))
            require(stats["winner_changed_clips"] == sum(a[0] != b[0] for a, b in pairs)
                    and stats["top3_changed_clips"] == sum(a != b for a, b in pairs),
                    "Prediction changes disagree with diagnostics")


def score(root, path, continued=None, control=None):
    _, held = session.split(session.read(root / "index.json", low.INDEX))
    raw = path.read_bytes()
    packet = json.loads(raw)
    keys = {"protocol", "predictions", "bank", "diagnostics"} | ({"extra"} if continued else set())
    require(set(packet) == keys and packet["protocol"] == protocol(continued is not None),
            "Wrong token memory provenance")
    validate_stats(packet, held, continued)
    if control:
        original = json.loads(control.read_bytes())
        require(original["protocol"] == session.protocol(low.INDEX)
                and original["predictions"]["unique24_raw"] == packet["predictions"]["projection"],
                "Historical ordered control differs")
    extra = extra_score(continued, packet["extra"]) if continued else None
    refs, short = session.reference_sets(root, held)

    def metrics(indices):
        return session.summarize(held, refs, packet["predictions"], indices, keys=ARMS, contrasts=CONTRASTS)

    results = metrics(range(len(held)))
    old = results["scores"]["projection"]
    return dict(protocol=packet["protocol"], primary="all.memory_vs_projection", selection=False,
                predictions_sha256=sha256(raw).hexdigest(), bank=packet["bank"], diagnostics=packet["diagnostics"],
                historical_control_reproduced=(old["errors"], old["exact"]) == (1474, 6),
                ordered_control_verified=bool(control), all=results, short=metrics(short), extra=extra)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    sub = cli.add_subparsers(dest="step", required=True)
    worker = sub.add_parser("predict")
    worker.add_argument("--extra", action="store_true")
    worker.set_defaults(output=Path("token-memory-predictions.json"))
    local = sub.add_parser("score")
    local.add_argument("--reserve", type=Path, required=True)
    local.add_argument("--predictions", type=Path, required=True)
    local.add_argument("--continued", type=Path)
    local.add_argument("--control", type=Path)
    local.add_argument("--output", type=Path, default=Path("token-memory-scores.json"))
    args = cli.parse_args()
    os.umask(0o077)
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a fresh output")
    result = predict(args.extra) if args.step == "predict" else score(
        args.reserve, args.predictions, args.continued, args.control)
    with args.output.open("xb") as stream:
        stream.write(session.encode(result))
    print(args.step, "verified", paired.digest(args.output), flush=True)
