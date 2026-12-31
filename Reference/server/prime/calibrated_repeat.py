"""Independent visual evidence for public LipType DEVELOPMENT only.

From server, with the pinned public crops and the two development tables:
    .venv/bin/python -B prime/calibrated_repeat.py --public-data-only \
        --phone /tmp/ls5k/frontier/liptype --logs data/prime-pilot/memory

Only NumPy and public cached observations. No model execution, inference on
test speakers, network, disk cache or app integration. Prints aggregates.

The mixed reader is primary. Stock repeats the same procedure on the same
recordings. Both are Python approximations of the whole-phrase matcher,
not native Quick. LipType labels are requested prompts, not independent
transcripts of actual performances. Take order is deterministic, not temporal.

Fixed screen: gain >=12 exact among 234 repeat queries, improvement on >=2
speakers, gain in the partial library, no new incorrect automatic matches on
any control, and fewer added false picks than the same rule without motion.
The controls overlap. Never add their denominators. No deployment decision.

The verified arm was specified first. Flow veto and flow extension are
exploratory follow-ups on the same development population after observing
that the first motion descriptor allowed a new hard-six error. Neither
may select a cutoff for the signed preview. A veto reverts to raw text.

Before any live proposal, collect public recordings of shorter standalone
prefixes, omitted qualifiers, changed recipients, same first name with a
different surname, negation flips and changed quantities. Reverse every pair:
store only one version, query the other, then swap. Keep matched repeats and
unrelated spontaneous speech in separate groups. Repeat after removing each
true target and after adding near-neighbor distractors. The text-only checks
below do not manufacture CTC scores or count these missing recordings as wins.
"""
import argparse
from collections import Counter, defaultdict
from hashlib import sha256
import json
import math
from pathlib import Path
import re
from time import perf_counter

import numpy as np

if __package__:
    from . import repeat_confidence as previous
else:
    import repeat_confidence as previous

gate, source = previous.gate, previous.study
LOGS = {"mixed": "6cea3380ef07dcad02144bfc34b8691715e5f9e7efd4cbede49398ecc77aa9dc",
        "stock": "b4ceac5691c05c3b08c8a6c3421332c208ef0995cb321c1a25a28a38056ce579"}
BINS, WIDTH = 24, 160
ARMS = ("current", "broader", "verified", "flow_veto", "flow_extend")
PANELS = ("repeats", "removed", "sparse_repeats", "unsaved", "cross_topic", "hard_six")


def require(ok, why):
    if not ok:
        raise ValueError(why)


def pool(cells):
    n = len(cells)
    t = np.arange(n)[None, :] * BINS
    edge = np.arange(BINS)[:, None] * n
    overlap = np.minimum(t+BINS, edge+n) - np.maximum(t, edge)
    return np.maximum(overlap, 0).astype(np.float32) @ cells.reshape(n, -1) / n


def quantized(values):
    # Exercise a fixed-size byte representation in memory, with no persistence.
    packed = np.rint(values * 127).astype(np.int8).astype(np.float32)
    return packed / np.maximum(np.linalg.norm(packed, axis=1, keepdims=True), 1)


def trajectory(frames):
    """24 time bins of speaker-centered mouth contrast and signed change.

    Average 8×8 cells in the central 64×80 crop. No encoder or inferred
    words. Remove per-frame lighting and the stationary component. Keep
    motion direction, including opening versus closing, across ±1 bin.
    """
    n = len(frames)
    require(frames.shape == (n, 88, 88) and frames.dtype == np.uint8 and 5 <= n <= 375,
            "Invalid public grayscale clip")
    cells = frames[:, 12:76, 4:84].reshape(n, 8, 8, 10, 8).mean((2, 4), dtype=np.float32).reshape(n, 80)
    cells -= cells.mean(1, keepdims=True)
    cells /= np.maximum(cells.std(1, keepdims=True), 5)
    shape = pool(cells)
    shape -= shape.mean(0)
    if np.mean(shape**2) < .001:
        return None
    padded = np.pad(shape, ((1, 1), (0, 0)), mode="edge")
    direction = padded[2:] - padded[:-2]

    def unit(x):
        norm = np.linalg.norm(x, axis=1, keepdims=True)
        return x / np.maximum(norm, max(float(norm.mean())*.25, 1e-6))

    return quantized(np.concatenate((unit(shape), .5 * unit(direction)), axis=1))


def flow(frames):
    """Block optical flow. Remove common translation before comparing speech."""
    n = len(frames)
    require(frames.shape == (n, 88, 88) and frames.dtype == np.uint8 and 5 <= n <= 375,
            "Invalid public grayscale clip")
    image = frames[:, 12:76, 4:84].reshape(n, 32, 2, 40, 2).mean((2, 4), dtype=np.float32)
    image -= image.mean((1, 2), keepdims=True)
    dt, dy, dx = np.gradient(image)

    def local(a, b):
        return (a*b).reshape(n, 8, 4, 10, 4).mean((2, 4)).reshape(n, 80)

    # Ridge-stabilized least squares for the brightness-constancy equation.
    xx, yy, xy = local(dx,dx)+1, local(dy,dy)+1, local(dx,dy)
    xt, yt = local(dx,dt), local(dy,dt)
    determinant = xx*yy-xy*xy
    u = (xy*yt-yy*xt) / determinant
    v = (xy*xt-xx*yt) / determinant
    for field in (u, v):
        field -= np.median(field, axis=1, keepdims=True)
    motion = pool(np.clip(np.concatenate((u,v), axis=1), -2, 2))
    if np.mean(motion**2) < 1e-5:
        return None
    return quantized(motion / np.maximum(np.linalg.norm(motion, axis=1, keepdims=True), .1))


def similarities(queries, samples):
    """Independent banded motion scores. No candidate IDs or text."""
    def matrix(items):
        return np.stack([x if x is not None else np.zeros((BINS, WIDTH), np.float32)
                         for x in items]).reshape(-1, WIDTH)

    m, n = len(queries), len(samples)
    dots = (matrix(queries) @ matrix(samples).T).reshape(m, BINS, n, BINS)
    costs = np.maximum(1 - dots.transpose(1, 3, 0, 2), 0)**2
    inf = np.full((m, n), np.inf, dtype=np.float32)
    last = [np.zeros_like(inf)] + [inf] * BINS
    for i in range(1, BINS+1):
        row = [inf] * (BINS+1)
        for j in range(max(1, i-4), min(BINS, i+4)+1):
            c = costs[i-1, j-1]
            row[j] = np.minimum(last[j-1]+2*c, np.minimum(last[j], row[j-1])+c+.05)
        last = row
    result = 1 - np.sqrt(last[-1] / (2*BINS))
    result[[x is None for x in queries], :] = -np.inf
    result[:, [x is None for x in samples]] = -np.inf
    return result


def development_logs(folder):
    """Reject any changed split before constructing a single feature."""
    tables = {}
    for reader, digest in LOGS.items():
        file = folder / f"memory-{reader}-dev.json"
        require(not folder.is_symlink() and not file.is_symlink() and file.is_file(), "Missing development log")
        data = file.read_bytes()
        require(sha256(data).hexdigest() == digest, "Unrecognized development log")
        cache = json.loads(data)
        previous.development(cache)
        tables[reader] = cache
    return tables


def load(folder, key, inventory):
    match = re.fullmatch(r"liptype_p(\d\d)_v(?:07|10)_ph\d\d_[0-9a-f]{10}", key)
    require(match and int(match[1]) in source.DEVELOPMENT, "Only public development users are permitted")
    path = folder / (key + ".gray")
    require(path.is_file() and not path.is_symlink(), "Missing or linked public crop")
    raw = path.read_bytes()
    require(sha256(raw).hexdigest() == inventory[key]["sha256"]
            and len(raw) == inventory[key]["frames"] * 7744, "Changed development pixels")
    return np.frombuffer(raw, np.uint8).reshape(-1, 88, 88)


def sparse(samples):
    """Freeze one quarter of each library without visiting any later query."""
    order = sorted(range(len(samples)), key=lambda i: sha256(("quarter:"+samples[i]).encode()).digest())
    return tuple(order[:max(1, len(samples)//4)])


def rank(entries, selected):
    return sorted((i for i in selected if entries[i].ratio >= .60), key=lambda i: -entries[i].sim)


def risky(text):
    """Conservative exclusion for new overrides, not a general name detector."""
    words = gate.words(text)
    phrase = " ".join(words)
    return bool(gate.markers(text) or set(words) & {"don", "won", "couldn", "wouldn", "shouldn", "isn",
                "didn", "hasn", "haven", "wasn", "aren", "t", "mr", "mrs", "ms", "dr", "professor"}
                or re.search(r"\b(my name|this is|i am|i m|send to|tell|call|email|meet|ask|message)\b", phrase))


def shortened(text, alternative):
    """Audit only. A shorter intelligible clause may be the whole intended message."""
    a, b = sorted((gate.words(text), gate.words(alternative)), key=len)
    return 2 <= len(a) < len(b) and any(b[i:i+len(a)] == a for i in range(len(b) - len(a) + 1))


def decisions(entries, paths, eligible):
    """Current automatic policy proxy and a fixed broader, protected screen."""
    if not eligible:
        return None, None
    first = eligible[0]
    r = entries[first]
    lead = r.sim - entries[eligible[1]].sim if len(eligible) > 1 else 0
    previous_minimum = .88 if r.duration < 16 else (.72 if r.support else .76)
    if r.agrees and r.sim >= previous_minimum and (len(eligible) == 1 or lead >= .055):
        return first, first
    if (r.duration < 24 or not r.agrees or r.fragile or r.ratio < .68 or not 5 <= r.length <= 24
            or r.sim < .48 or not gate.words(paths[0]) or gate.words(paths[0]) == gate.words(r.text)
            or any(gate.edits(r.text, p) == 1 for p in paths[1:])):
        return None, None
    absolute = r.sim >= .58 and r.cost <= 3.5 and r.gap <= 2.5 and (len(eligible) == 1 or lead >= .08)
    relative = len(eligible) >= 6 and r.sim >= .53 and lead >= .125 and r.cost <= 4.7 and r.gap <= 3.5
    if absolute or relative:
        return first, first
    if (len(eligible) >= 6 and lead >= .055 and r.cost <= 6 and r.gap <= 5
            and not any(risky(t) for t in (r.text, *paths))):
        return None, first
    return None, None


def motion_pick(eligible, scores, background):
    """Require agreement, an absolute floor and separation from known nonmatches.

    Estimate the 95th percentile only from distinct stored recordings in
    the currently available bank. The omitted target never affects it.
    """
    valid = [i for i in eligible if np.isfinite(scores[i])]
    if len(valid) < 6:
        return None
    order = sorted(valid, key=lambda i: -scores[i])
    first = order[0]
    pairs = background[np.ix_(valid, valid)][np.triu_indices(len(valid), 1)]
    noise = float(np.quantile(pairs, .95, method="higher"))
    if scores[first] >= max(.25, noise) and scores[first] - scores[order[1]] >= .04:
        return first
    return None


def flow_check(eligible, candidate, scores, background, *, extend):
    """Only enrollment pairs set the reference distribution for this library."""
    if candidate is None or len(eligible) < 6:
        return None if extend else candidate
    valid = [i for i in eligible if np.isfinite(scores[i])]
    if len(valid) < 6 or candidate not in valid:
        return None if extend else candidate
    values = background[np.ix_(valid, valid)][np.triu_indices(len(valid), 1)]
    threshold = np.quantile(values, .95 if extend else .5, method="higher")
    if scores[candidate] < threshold:
        return None
    if extend and sum(scores[i] > scores[candidate] for i in valid) >= math.ceil(len(valid)/10):
        return None
    return candidate


def evaluate_query(entries, paths, selected, scores, background, combined, reference):
    eligible = rank(entries, selected)
    current, broader = decisions(entries, paths, eligible)
    motion = motion_pick(eligible, scores, background)
    verified = broader if broader == motion else current
    veto = flow_check(eligible, current, combined, reference, extend=False)
    extension = veto if current is not None else flow_check(eligible, broader, combined, reference, extend=True)
    return dict(current=current, broader=broader, verified=verified,
                flow_veto=veto, flow_extend=extension,
                nearest=eligible[0] if eligible else None, motion=motion, eligible=len(eligible))


def record(total, entries, paths, target, selected, result):
    """Only the scorer sees the target. Keep raw text and identities out of the report."""
    ref = entries[target].text
    raw = gate.edits(ref, paths[0])
    present = target in selected
    nearest, motion = result["nearest"], result["motion"]
    total.update(queries=1, present=int(present), raw_errors=raw, words=len(gate.words(ref)),
                 raw_exact=int(raw == 0), six_eligible=int(result["eligible"] >= 6),
                 nearest_correct=int(nearest == target), motion_selected=int(motion is not None),
                 motion_correct=int(motion == target), motion_rescues_nearest=int(motion == target != nearest),
                 wrong_agreement=int(motion is not None and motion == nearest != target))
    for method in ARMS:
        picked = result[method]
        active = picked is not None
        errors = gate.edits(ref, entries[picked].text) if active else raw
        added = active and result["current"] is None
        vetoed = not active and result["current"] is not None
        for name, value in dict(errors=errors, exact=errors == 0, hits=picked == target,
                                wrong=active and picked != target, hurt=errors > raw,
                                added=added, added_wrong=added and picked != target,
                                context_flags=active and any(shortened(entries[picked].text,p) for p in paths),
                                marker_wrong=active and gate.markers(entries[picked].text) != gate.markers(ref),
                                lost_hits=vetoed and result["current"] == target,
                                stopped_wrong=vetoed and result["current"] != target).items():
            total[method+"_"+name] += int(value)


def panels(samples, query, entries, target, subset):
    full = tuple(range(len(samples)))
    absent = tuple(i for i in full if i != target)
    yield "repeats", full
    yield "removed", absent
    yield ("sparse_repeats" if target in subset else "unsaved"), subset
    opposite = tuple(i for i,k in enumerate(samples) if k.split("_")[2] != query.split("_")[2])
    if opposite:
        require(target not in opposite, "Shared prompt across topics")
        yield "cross_topic", opposite
    ranked = rank(entries, absent)
    if len(ranked) >= 6:
        yield "hard_six", (ranked[0], *ranked[-5:])


def person(cache, samples, queries, references, scores, combined):
    require(cache["samples"] == samples and [q["id"] for q in cache["queries"]] == queries
            and cache["phrases"] == [references[k] for k in samples], "Unpaired development data")
    names = cache["phrases"]
    require(len({tuple(gate.words(t)) for t in names}) == len(names), "Duplicate enrollment")
    subset = sparse(samples)
    n = len(samples)
    totals = defaultdict(Counter)
    for q, motion, joint in zip(cache["queries"], scores[n:], combined[n:], strict=True):
        paths = q["paths"]
        entries = gate.evidence(cache, q)
        target = names.index(references[q["id"]])
        for key, selected in panels(samples, q["id"], entries, target, subset):
            result = evaluate_query(entries, paths, selected, motion, scores[:n], joint, combined[:n])
            record(totals[key], entries, paths, target, selected, result)
    return totals


def precision_scenario(present, absent, arm, prevalence):
    """Illustrative base-rate calculation, not a forecast or a safety bound."""
    assert 0 < prevalence < 1
    true = prevalence * present[arm+"_hits"] / present["queries"]
    wrong = (prevalence * present[arm+"_wrong"] / present["queries"]
             + (1-prevalence) * absent[arm+"_wrong"] / absent["queries"])
    return dict(true_per_10000=round(true*10000, 2), false_per_10000=round(wrong*10000, 2),
                precision=round(true/(true+wrong), 4) if true+wrong else None)


def summarize(people):
    totals = {key: Counter() for key in PANELS}
    gains = []
    for person in people:
        for key, counts in person.items():
            totals[key].update(counts)
        full = person["repeats"]
        gains.append(full["verified_exact"] - full["current_exact"])
    full, sparse_repeats = totals["repeats"], totals["sparse_repeats"]
    require(full["queries"] == totals["removed"]["queries"] == 234 and
            sparse_repeats["queries"] + totals["unsaved"]["queries"] == 234, "Incomplete replay")
    screen = dict(gain_at_least_12=sum(gains) >= 12, speakers_improved=sum(x>0 for x in gains) >= 2,
                  sparse_gain=sparse_repeats["verified_exact"] > sparse_repeats["current_exact"],
                  no_added_wrong=all(not t["verified_added_wrong"] for t in totals.values()),
                  rejects_false_matches=any(t["broader_added_wrong"] > t["verified_added_wrong"] for t in totals.values()))
    scenarios = {str(p): {arm: precision_scenario(sparse_repeats, totals["unsaved"], arm, p) for arm in ARMS}
                 for p in (.01, .05, .1)}
    return dict(panels=totals, repeat_exact_gain_by_active_speaker=sorted(gains), conditions=screen,
                illustrative_sparse_prevalence=scenarios,
                passes_development_screen=all(screen.values()))


def run(folder, logs):
    require(folder.is_dir() and not folder.is_symlink(), "Expected pinned public LipType folder")
    tables = development_logs(logs)
    refs, inventory, groups = source.phone(folder, "dev")
    require(set(groups) == source.DEVELOPMENT, "Incorrect public population")
    results = {k: [] for k in LOGS}
    times, flow_times = [], []
    for user, (samples, queries) in sorted(groups.items()):
        if not queries:
            continue
        bank, velocities = [], []
        for key in samples + queries:
            pixels = load(folder, key, inventory)
            start = perf_counter()
            bank.append(trajectory(pixels))
            times.append((perf_counter() - start) * 1000)
            start = perf_counter()
            velocities.append(flow(pixels))
            flow_times.append((perf_counter() - start) * 1000)
        n = len(samples)
        scores = similarities(bank, bank[:n])
        combined = (scores + similarities(velocities, velocities[:n])) * .5
        for reader in LOGS:
            result = person(tables[reader][str(user)], samples, queries, refs, scores, combined)
            results[reader].append(result)
    return dict(split="dev", primary="mixed", users=len(groups), active_users=len(results["mixed"]),
                native=False, deployment=False, streams_overlap=True, bytes_per_descriptor=BINS*WIDTH,
                median_shape_ms=float(np.median(times)), median_flow_ms=float(np.median(flow_times)),
                **{k: summarize(v) for k,v in results.items()})


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--phone", type=Path, required=True)
    cli.add_argument("--logs", type=Path, required=True)
    args = cli.parse_args()
    print(json.dumps(run(args.phone, args.logs), allow_nan=False, indent=2))
