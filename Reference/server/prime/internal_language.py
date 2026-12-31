r"""Blinded public comparison of fixed English fusion and internal LM subtraction.

Use lowshot_advance.py's reserve/ and continued-blind/ plus the reviewed
session_transfer.py dependencies, lm_en_subword.zip, base.pth and prior.pt.
Both cohorts, all three arms and both coefficients are fixed before inference.

    python -Bu prime/internal_language.py --public-data-only predict

Return only internal-predictions.json privately to the scoring machine.

    python -B prime/internal_language.py --public-data-only score \
        --reserve /tmp/ls5k/reserve --continued /tmp/ls5k/frontier/conversation-mix/continued \
        --predictions internal-predictions.json --output internal-scores.json

Optional, separate TaL development check on the unadapted mixed reader:
    python -Bu prime/internal_language.py --public-data-only dev

Internal LM estimation (https://arxiv.org/abs/2011.01991) motivates a
prefix-only control. Remove the visual cross-attention residual at all six
decoder layers. The resulting language score is an estimate. Subtract half
the external LM coefficient to limit rare-token amplification. Keep the
existing visual shortlist, final CTC weight, EOS scoring and beam width.

Primary endpoint: compensated vs external word errors across the original
200 messages. The other 300 are a separate regression check. The two shorter
subsets are nested. One speaker, previously studied cohorts, no selection.
"""
import argparse
from hashlib import sha256
import json
import math
import os
from pathlib import Path
from statistics import median
import time
from types import SimpleNamespace

import torch

if __package__:
    from . import lowshot_advance as low
else:
    import lowshot_advance as low

session, few, require = low.session, low.few, low.require
fusion, paired = session.fusion, session.paired
ARMS = ("raw", "external", "compensated")
CONTRASTS = (("compensated", "external"), ("external", "raw"), ("compensated", "raw"))
INTERNAL_WEIGHT = .15


def protocol():
    design = session.protocol(low.INDEX)
    design["frames_per_pass"] = design["frames_per_pass"]["unique24"]
    return dict(**design, version=1, training="unique24", clips_per_pass=24,
                extra_inventory_sha256=low.INVENTORY, arms=list(ARMS),
                estimator="bypass_source_attention", internal_weight=INTERNAL_WEIGHT,
                ctc_weight=.1, selection=False)


class InternalPrior:
    """Causal self-attention and feed-forward residuals of the frozen decoder.

    A zero encoder can still contribute the learned value and output biases.
    Here the entire source branch is absent. Cache only keys and values for
    prefix self-attention. Never reuse a hidden state conditioned on video.
    """

    def __init__(self, decoder):
        require(decoder.normalize_before and decoder.output_layer is not None and len(decoder.decoders)
                and not any(m.training for m in decoder.modules())
                and not any(p.requires_grad for p in decoder.parameters())
                and all(b.normalize_before and not b.concat_after for b in decoder.decoders),
                "Expected the frozen pre-normalized Auto-AVSR decoder")
        self.decoder = decoder
        self.depth = len(decoder.decoders)

    def __call__(self, ids, cache):
        batch, length = ids.shape
        require(length > 0 and ((length == 1 and cache is None) or
                (length > 1 and cache is not None and len(cache) == self.depth)),
                "Incomplete internal LM prefix")
        # The standard embedding supplies the exact position and scaling.
        x = self.decoder.embed(ids)[:, -1:]
        updated = []
        for i, block in enumerate(self.decoder.decoders):
            attn = block.self_attn
            z = block.norm1(x)
            q, k, v = attn.forward_qkv(z, z, z)
            kv = torch.cat((k, v), -1)
            if cache is not None:
                require(cache[i].shape == (batch, attn.h, length - 1, 2 * attn.d_k),
                        "Wrong internal LM cache shape")
                kv = torch.cat((cache[i], kv), 2)
            updated.append(kv)
            k, v = kv.chunk(2, -1)
            # The sole query is the last token. All cached keys are visible.
            weights = q @ k.transpose(-2, -1) / math.sqrt(attn.d_k)
            x = x + attn.forward_attention(v, weights, None)
            x = x + block.feed_forward(block.norm3(x))
        logits = self.decoder.output_layer(self.decoder.after_norm(x[:, 0]))
        return logits.log_softmax(-1), updated


class CompensatedDecoder:
    """Append the independent prior cache to the normal beam-reordered states."""

    def __init__(self, external):
        self.external = external
        self.prior = InternalPrior(external.decoder)

    def forward_one_step(self, ids, causal, memory, valid, cache):
        depth = self.prior.depth
        original, internal = (None, None) if cache is None else (cache[:-depth], cache[-depth:])
        log_prior, updated = self.prior(ids, internal)
        finite = torch.isfinite(log_prior).all()
        fused, original = self.external.forward_one_step(ids, causal, memory, valid, original)
        require(fused.shape == log_prior.shape and finite, "Invalid internal LM scores")
        # beam.read multiplies the whole beam score by .9. The finite prior
        # leaves all previously excluded tokens at negative infinity.
        scores = fused - (INTERNAL_WEIGHT / .9) * log_prior
        return scores, [*original, *updated]


def readers(model, language):
    external = fusion.with_lm(model.video, language)
    corrected = SimpleNamespace(**vars(external))
    corrected.decoder = CompensatedDecoder(external.decoder)
    return dict(raw=model, external=SimpleNamespace(video=external, tokens=model.tokens),
                compensated=SimpleNamespace(video=corrected, tokens=model.tokens))


def fit(model, support):
    rows = session.support(support)["unique24"]
    layer = model.video.proj_encoder
    initial = layer.weight.detach().clone()
    projection = few.learn(model, few.features(model, rows), rows)
    require(projection.shape == initial.shape and projection.isfinite().all()
            and torch.equal(layer.weight, initial) and not layer._forward_hooks,
            "Changed base projection or invalid 24-clip fit")
    return projection


@torch.inference_mode()
def decode(variants, rows, projection):
    """Preserve original batching, padding and temporary projection hooks."""
    require(len(rows) in (200, 300) and all(r["role"] == "check" and "reference" not in r for r in rows),
            "Expected only blinded queries")
    active = sorted((r for r in rows if r["path"]), key=lambda r: r["frames"])
    features = few.features(variants["raw"], active)
    updates = {r["user"]: projection for r in active}
    outputs, timings = {k: {} for k in ARMS}, {k: [] for k in ARMS}
    for start in range(0, len(active), fusion.BATCH):
        batch = active[start:start + fusion.BATCH]
        offset = (start // fusion.BATCH) % len(ARMS)
        # Rotate first position. Time from cached visual features through
        # text conversion, including encoder, search and CTC reranking.
        for key in ARMS[offset:] + ARMS[:offset]:
            torch.cuda.synchronize()
            then = time.perf_counter()
            choices = few.predict(variants[key], features, batch, updates, fusion.WIDTH)
            torch.cuda.synchronize()
            timings[key].append(time.perf_counter() - then)
            outputs[key].update((r["id"], path) for r, path in zip(batch, choices, strict=True))
        if (start + len(batch)) % 60 == 0 or start + len(batch) == len(active):
            print("Decoded", start + len(batch), "of", len(active), "in all arms", flush=True)
    predictions = {k: [outputs[k][r["id"]] if r["path"] else [""] for r in rows] for k in ARMS}
    session.validate(predictions, rows, keys=ARMS)
    return dict(predictions=predictions, seconds=timings)


def predict():
    design = protocol()
    support, held = low.reserve()
    later = low.blind_extra(support + held)
    model = fusion.visual_model()
    language = fusion.load_lm(Path("lm_en_subword.zip")).cuda()
    projection = fit(model, support)
    variants = readers(model, language)
    print("Fixed unique24 projection and three decoders", flush=True)
    return dict(protocol=design, reserve=decode(variants, held, projection),
                extra=decode(variants, later, projection))


def timing(seconds, rows):
    """Throughput for sorted batches, not single-message latency on a Mac."""
    n = sum(bool(r["path"]) for r in rows)
    require(set(seconds) == set(ARMS), "Missing timed arms")
    result = {}
    for key in ARMS:
        values = seconds[key]
        require(isinstance(values, list) and len(values) == math.ceil(n / fusion.BATCH)
                and all(type(t) in (float, int) and math.isfinite(t) and t > 0 for t in values),
                "Invalid batch timings")
        full = sorted(values[1:n // fusion.BATCH])
        require(full, "Missing full batches after warmup")
        result[key] = dict(full_batches=len(full), median_batch_ms=1000 * median(full),
                           p90_batch_ms=1000 * full[math.ceil(.9 * len(full)) - 1],
                           clips_per_second=len(full) * fusion.BATCH / sum(full))
    return result


def panel(refs, groups, predictions, *, unit):
    """Use session resampling for one speaker and speaker resampling for TaL."""
    counts = [len(fusion.beam.ev.words(r)) for r in refs]
    require(len(refs) == len(groups) and unit in ("reserve", "extra", "dev"), "Wrong evaluation groups")
    observed = sorted(set(groups))
    if unit == "reserve":
        require(tuple(observed) == session.SESSIONS, "Wrong reserve sessions")
    truth = [fusion.markers(r) for r in refs]
    scores, costs, words, markers = {}, {}, {}, {}
    for key in ARMS:
        paths = predictions[key]
        scores[key], costs[key] = paired.metrics(refs, paths)
        words[key] = [fusion.beam.ev.words(row[0]) for row in paths]
        markers[key] = [fusion.markers(row[0]) for row in paths]
        scores[key]["marker_mismatch_clips"] = sum(a != b for a, b in zip(truth, markers[key], strict=True))
    comparisons = {}
    for after, before in CONTRASTS:
        pair = (groups, counts, costs[before], costs[after])
        if unit == "reserve":
            result = session.compare(*pair)
        else:
            result = paired.compare(*pair)
            if unit == "extra":
                for field in ("improved", "hurt"):
                    result["sessions_"+field] = result.pop("speakers_"+field)
            edits = list(zip(costs[before], costs[after], strict=True))
            result.update(exact_gained=sum(b == 0 < a for a,b in edits),
                          exact_lost=sum(a == 0 < b for a,b in edits))
        changed = sum(a != b for a,b in zip(words[before], words[after], strict=True))
        marks = list(zip(truth, markers[before], markers[after], strict=True))
        result.update(changed=changed, change_rate=changed / len(refs),
                      marker_changes=sum(a != b for _,a,b in marks),
                      new_marker_mismatch=sum(r == a and r != b for r,a,b in marks),
                      resolved_marker_mismatch=sum(r != a and r == b for r,a,b in marks))
        comparisons[after+"_vs_"+before] = result
    unit_name = "speakers" if unit == "dev" else "sessions"
    return dict(clips=len(refs), words=sum(counts), scores=scores, comparisons=comparisons,
                **{unit_name: len(observed)})


def subset(rows, refs, packet, indices, unit):
    labels = [refs[i] for i in indices]
    groups = [rows[i]["session"] for i in indices]
    choices = {k: [packet["predictions"][k][i] for i in indices] for k in ARMS}
    return dict(failures=sum(not rows[i]["path"] for i in indices),
                **panel(labels, groups, choices, unit=unit))


def score(root, continued, path):
    """Only the local scoring command can read sealed evaluation references."""
    require(path.is_file() and not path.is_symlink() and path.stat().st_size < 32_000_000,
            "Expected local predictions")
    raw = path.read_bytes()
    data = json.loads(raw)
    require(set(data) == {"protocol", "reserve", "extra"} and data["protocol"] == protocol(),
            "Wrong prediction provenance")
    support, held = session.split(session.read(root / "index.json", low.INDEX))
    extra = low.extra_rows(continued)
    require({r["sha256"] for r in extra}.isdisjoint(r["sha256"] for r in support + held),
            "Overlapping cohorts")
    times = {}
    for key, rows in (("reserve", held), ("extra", extra)):
        require(set(data[key]) == {"predictions", "seconds"}, "Unexpected prediction fields")
        session.validate(data[key]["predictions"], rows, keys=ARMS)
        times[key] = timing(data[key]["seconds"], rows)
    refs, short = session.reference_sets(root, held)
    labels = session.read(continued / "manifest.json", low.MANIFEST)[-300:]
    require([r["id"] for r in labels] == [r["id"] for r in extra], "Incorrect additional order")
    later = [r["reference"] for r in labels]
    counts = [len(fusion.beam.ev.words(r)) for r in later]
    brief = [i for i,n in enumerate(counts) if n <= 8]
    require(all(5 <= n <= 10 for n in counts) and
            (len(counts), sum(counts), len(brief), sum(counts[i] for i in brief)) == (300, 2426, 163, 1117),
            "Unexpected additional cohort")
    report = dict(protocol=protocol(), predictions_sha256=sha256(raw).hexdigest(), selection=False,
                  primary="reserve.all.compensated_vs_external", bootstrap_draws=paired.DRAWS,
                  bootstrap_seed=paired.SEED, timing_scope="CUDA full batches after warmup, cached frontend")
    for key, rows, answers, nested in (("reserve", held, refs, short), ("extra", extra, later, brief)):
        report[key] = dict(all=subset(rows, answers, data[key], range(len(rows)), key),
                           short=subset(rows, answers, data[key], nested, key), timing=times[key])
        baseline = report[key]["all"]["scores"]["raw"]
        historical = (1474, 6) if key == "reserve" else (1460, 20)
        report[key]["historical_raw_reproduced"] = (baseline["errors"], baseline["exact"]) == historical
    return report


@torch.inference_mode()
def dev():
    """Independent development diagnostic. The prior here has no speaker fit."""
    model = fusion.visual_model()
    language = fusion.load_lm(Path("lm_en_subword.zip")).cuda()
    data = fusion.cohort(model, "dev")
    hypotheses = {k: fusion.beam.predict(v, data.inputs, fusion.WIDTH)
                  for k,v in readers(model, language).items()}
    result = panel(data.refs, data.groups, hypotheses, unit="dev")
    baseline = result["scores"]["raw"]
    require((baseline["errors"], baseline["exact"]) == (435, 5), "Unmatched TaL development control")
    return dict(split="dev", selection=False, support=0, dataset_sha256=data.fingerprint,
                prior_sha256=paired.PUBLIC_PRIOR, lm_sha256=fusion.WEIGHTS, lm_weight=fusion.LM_WEIGHT,
                internal_weight=INTERNAL_WEIGHT, beam=fusion.WIDTH, visual_top=fusion.VISUAL_TOP,
                bootstrap_draws=paired.DRAWS, bootstrap_seed=paired.SEED, **result)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    modes = cli.add_subparsers(dest="step", required=True)
    modes.add_parser("predict").set_defaults(output=Path("internal-predictions.json"))
    modes.add_parser("dev").set_defaults(output=Path("internal-dev.json"))
    local = modes.add_parser("score")
    local.add_argument("--reserve", type=Path, required=True)
    local.add_argument("--continued", type=Path, required=True)
    local.add_argument("--predictions", type=Path, required=True)
    local.add_argument("--output", type=Path, default=Path("internal-scores.json"))
    args = cli.parse_args()
    os.umask(0o077)
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a new output")
    if args.step == "score":
        result = score(args.reserve, args.continued, args.predictions)
    else:
        require(torch.cuda.is_available(), "Use the isolated CUDA worker")
        torch.set_num_threads(1)
        torch.set_num_interop_threads(1)
        result = predict() if args.step == "predict" else dev()
    with args.output.open("xb") as stream:
        stream.write(session.encode(result))
    print(args.step, "verified", paired.digest(args.output), flush=True)
