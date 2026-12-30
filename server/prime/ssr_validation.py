"""Offline Mac-only proxy checks on fixed stock predictions and returned crops.

No model, reference-dependent cropping, remapping, tuning or decoding. Relative
offsets use intersections only. They never create new predictions or labels.
"""
import argparse
from collections import Counter
from contextlib import nullcontext
from hashlib import file_digest, sha256
import json
import os
from pathlib import Path
import re
import sys
import tarfile

import numpy as np

if __package__:
    from . import ssr_direct as direct, ssr_proxy as proxy, ssr_proxy_report as mac
else:
    import ssr_direct as direct
    import ssr_proxy as proxy
    import ssr_proxy_report as mac

DRAWS = 9999
SEED = 20261226
OLD_TAR = "26001ce79cf4436dd0fbf03f2e93b13d4be6deabc88d5fb26ed9e370fe8084ce"
OLD_PRED = "f100f58bb7327bcb136fc27a4662f175866c1c2223a6d0f271c8c864d7ba34d7"
DIRECT_INDEX = "8d0fcbec0f151634e3bab283c895a4516a7352b2fc135f1016db070f5b72d07e"
DIRECT_TAR = "c792133021f17b168fbae9621eefbe598af691634c67e26de365c32640a92447"
DIRECT_PRED = "6013d364392dbf7f95db4dc3323fb9844485cff683b60ea05197507476e82203"
EVIDENCE = {"origin": (direct.OLD_INDEX, OLD_TAR, OLD_PRED),
            "direct": (DIRECT_INDEX, DIRECT_TAR, DIRECT_PRED)}


def motion(x):
    """Describe post-resampling lip motion. The span is a timing proxy only."""
    lower = x[:, 23:65, 16:72].astype(np.float32)
    changes = np.abs(np.diff(lower, axis=0)).mean((1, 2))
    smooth = np.convolve(changes, np.full(5, .2), "same")
    low, high = np.percentile(smooth, [10, 90])
    active = np.flatnonzero(smooth > low + .25*(high-low))
    q = max(1, len(changes)//4)
    # Outermost run of rows/cols repeated identically in every frame.
    def pads(arr):
        different = np.flatnonzero(np.any(arr[:, 1:] != arr[:, :-1], axis=(0, 2)))
        return (int(different[0]), int(arr.shape[1]-2-different[-1])) if len(different) else (0, 0)
    top, bottom = pads(x)
    left, right = pads(x.swapaxes(1, 2))
    return dict(frames=len(x), left=left, right=right, top=top, bottom=bottom,
                span=int(active[-1]-active[0]+1) if len(active) else 0,
                brightness=float(lower.mean()), contrast=float(lower.std()),
                first=float(changes[:q].mean()), middle=float(changes[q:-q].mean()),
                last=float(changes[-q:].mean()), stationary=float(np.mean(changes == 0)))


def crops(path, index, expected):
    """Verify complete, unaltered tar members against the externally supplied digest."""
    proxy.require(not path.is_symlink() and path.is_file(), "unsafe public archive")
    with path.open("rb") as stream:
        proxy.require(file_digest(stream, "sha256").hexdigest() == expected, "wrong public archive")
    rows = proxy.validate_index(json.loads(index))
    names = {row["path"]: row for row in rows if row["frames"]}
    with tarfile.open(path, mode="r:") as archive:
        members = {}
        for member in archive:
            if member.isdir():
                continue
            name = Path(member.name).name
            proxy.require(member.isfile() and not member.issparse() and name not in members,
                          "invalid or duplicate archive member")
            members[name] = member
        proxy.require(set(members) == set(names) | {"SOURCE.txt", "index.json"}, "unexpected crop inventory")
        def data(name, n):
            proxy.require(members[name].size == n, "wrong member size")
            return archive.extractfile(members[name]).read()
        proxy.require(data("index.json", len(index)) == index
                      and data("SOURCE.txt", len(proxy.SOURCE)) == proxy.SOURCE, "wrong archived protocol")
        measures = []
        for row in rows:
            if not row["frames"]:
                measures.append(dict(frames=0, span=0))
                continue
            raw = data(row["path"], proxy.FRAME*row["frames"])
            proxy.require(sha256(raw).hexdigest() == row["sha256"], "wrong crop pixels")
            measures.append(motion(np.frombuffer(raw, np.uint8).reshape(-1, 88, 88)))
    return measures


def overlap(a, b):
    return sum(min(n, b[w]) for w, n in a.items())


def trigrams(tokens):
    chars = " ".join(tokens)
    return Counter(chars[i:i+3] for i in range(len(chars)-2))


def scores(answers, outputs):
    """Rows are reference prompts. Columns are clip hypotheses. No matching by ID here."""
    refs = [mac.words(a["reference"]) for a in answers]
    guesses = [mac.words(o["hypothesis"]) for o in outputs]
    document_frequency = Counter(w for r in refs for w in set(r))
    rare = {w for w, count in document_frequency.items() if count == 1 and len(w) >= 4}
    rgrams, hgrams = list(map(trigrams, refs)), list(map(trigrams, guesses))
    refbag, hypbag = list(map(Counter, refs)), list(map(Counter, guesses))
    shape = len(refs), len(guesses)
    mats = {k: np.zeros(shape) for k in ("words_shared", "rare_shared", "word_f1", "trigram_dice", "errors")}
    for i, r in enumerate(refbag):
        for j, h in enumerate(hypbag):
            shared = overlap(r, h)
            mats["words_shared"][i, j] = shared
            mats["rare_shared"][i, j] = len(rare.intersection(r).intersection(h))
            mats["word_f1"][i, j] = 2*shared / (len(refs[i])+len(guesses[j]))
            mats["trigram_dice"][i, j] = 2*overlap(rgrams[i], hgrams[j]) / max(
                1, sum(rgrams[i].values()) + sum(hgrams[j].values()))
            mats["errors"][i, j] = sum(mac.edits(answers[i]["reference"], outputs[j]["hypothesis"]))
    return mats, refs, guesses, rare


def timing_check(answers, numbers, measures):
    """Reproduce the published Hush reporting denominator only, without rescoring."""
    # r6_silent_eval.items('report') uses IDs above 147. Its word rule keeps
    # apostrophes within words, whereas the app counts these pieces separately.
    sizes = [len(re.findall(r"[a-z0-9']+", r["reference"].lower().replace("’", "'"))) for r in answers]
    selected = np.flatnonzero(numbers > 147)
    words = sum(sizes[i] for i in selected)
    frames = sum(measures[i]["frames"] for i in selected)
    return dict(sample_words=sum(sizes), report_clips=len(selected), report_words=words,
                report_frames=frames, report_words_per_second=round(25*words/frames, 2))


def permutations(kinds, draws, seed):
    """Shuffle video assignments within each given stratum independently for each draw."""
    rng = np.random.default_rng(seed)
    out = np.tile(np.arange(len(kinds)), (draws, 1))
    for kind in sorted(set(kinds)):
        where = np.flatnonzero(kinds == kind)
        out[:, where] = rng.permuted(out[:, where], axis=1)
    return out


def test_stat(values, observed, smaller=False):
    # One-sided exploratory tail, including ties. No selection or multiplicity correction.
    better = values <= observed+1e-10 if smaller else values >= observed-1e-10
    return dict(value=round(float(observed), 6), null_mean=round(float(values.mean()), 6),
                p=round((1 + int(better.sum()))/(1+len(values)), 6))


def correlation(x, y, perm):
    x, y = x-x.mean(), y-y.mean()
    norm = np.sqrt(float(x@x)*float(y@y))
    if norm == 0:
        return None
    return test_stat((y[perm]*x).sum(axis=1)/norm, (x@y)/norm)


def wer_interval(errors, words, kinds, draws=DRAWS, seed=SEED):
    """Resample clips within prompt class. Conditional on this speaker and assignment."""
    rng = np.random.default_rng(seed)
    resampled = np.zeros((2, draws))
    for kind in sorted(set(kinds)):
        where = np.flatnonzero(kinds == kind)
        idx = rng.choice(where, size=(draws, len(where)), replace=True)
        resampled[0] += errors[idx].sum(axis=1)
        resampled[1] += words[idx].sum(axis=1)
    return np.round(np.percentile(resampled[0] / resampled[1], [2.5, 97.5]), 6).tolist()


def ranks(matrix, equal_lengths=None):
    """How well can each fixed hypothesis retrieve the intended text? Ties share credit."""
    scores = matrix.T
    allowed = np.ones_like(scores, dtype=bool)
    if equal_lengths is not None:
        allowed = equal_lengths[:, None] == equal_lengths[None, :]
    rivals = allowed.sum(1)-1
    used = rivals > 0
    if not used.any():
        return None
    target = np.diag(scores)[:, None]
    greater = ((scores > target) & allowed).sum(1)
    tied = ((scores == target) & allowed).sum(1)
    wins = (greater == 0) & used
    return dict(eligible=int(used.sum()), strict_best=int((wins & (tied == 1)).sum()),
                tie_adjusted_best=round(float((wins/tied).sum()), 4),
                chance_best=round(float((1/(rivals[used]+1)).sum()), 4),
                pairwise=round(float((1-(greater[used]+.5*(tied[used]-1))/rivals[used]).mean()), 6))


def offsets(numbers, mats, reference_chars, frames):
    """Use physical filename differences, never offsets within the sparse sample order."""
    results = {}
    for delta in range(-3, 5):
        i, j = np.where(numbers[None, :] - numbers[:, None] == delta)
        count = len(i)
        if not count:
            results[str(delta)] = dict(pairs=0)
            continue
        x, y = reference_chars[i], frames[j]
        valid = count >= 3 and np.ptp(x) and np.ptp(y)
        results[str(delta)] = dict(pairs=count,
            shared=int(mats["words_shared"][i, j].sum()), rare=int(mats["rare_shared"][i, j].sum()),
            trigram_dice=round(float(mats["trigram_dice"][i, j].mean()), 5),
            r_chars_frames=round(float(np.corrcoef(x, y)[0, 1]), 5) if valid else None)
    return results


def group(indices, kind, numbers, lengths, mats, refs, guesses, rare, measures):
    n = len(indices)
    local = {k: v[np.ix_(indices, indices)] for k, v in mats.items()}
    perm = permutations(kind[indices], DRAWS, SEED)
    tests = {}
    for name, matrix in local.items():
        scale = 1/n if name in ("trigram_dice", "word_f1") else 1
        tests[name] = test_stat(matrix[np.arange(n), perm].sum(1)*scale, np.trace(matrix)*scale, name == "errors")
    x, words, hyp, frames, span = (v[indices] for v in lengths)
    # A stricter sensitivity check holds reference word count fixed as well.
    strata = np.array([f"{k}-{w}" for k, w in zip(kind[indices], words, strict=True)])
    by_length = permutations(strata, DRAWS, SEED)
    conditioned = {}
    for name in ("words_shared", "rare_shared", "trigram_dice"):
        matrix = local[name]
        scale = 1/n if name == "trigram_dice" else 1
        conditioned[name] = test_stat(matrix[np.arange(n), by_length].sum(1)*scale, np.trace(matrix)*scale)
    for name, target, candidate in (("characters_frames", x, frames), ("characters_motion_span", x, span),
                                    ("reference_prediction_words", words, hyp), ("reference_words_frames", words, frames)):
        tests[name] = correlation(target, candidate, perm)
    geometry = {}
    for metric in measures[next(i for i in indices if measures[i]["frames"])]:
        values = [measures[i][metric] for i in indices if metric in measures[i]]
        geometry[metric] = np.round(np.percentile(values, [10, 50, 90]), 4).tolist()
    return dict(clips=n, words=int(words.sum()), predicted_words=int(hyp.sum()), frames=int(frames.sum()),
                wer_bootstrap_95=wer_interval(np.diag(local["errors"]), words, kind[indices]),
                rare_types=sum(len(rare.intersection(refs[i])) for i in indices),
                hypotheses_with_rare=sum(bool(rare.intersection(guesses[i])) for i in indices),
                full_words_per_second=round(25*float(words.sum())/frames.sum(), 4),
                prediction_words_vs_frames=round(float(np.corrcoef(hyp, frames)[0, 1]), 5),
                measures_p10_p50_p90=geometry, tests=tests, length_conditioned=conditioned,
                ranks={name: dict(all=ranks(local[name]), equal_reference_word_count=ranks(local[name], words))
                       for name in ("trigram_dice", "word_f1")},
                physical_offset=offsets(numbers[indices], local, x, frames))


def compare_origins(first, old_index, old_predictions, current, index, predictions):
    """Match by physical video number only, irrespective of sealed labels or row IDs."""
    def by_number(plan, rows, output):
        proxy.require(all(item["id"] == row["id"] == guess["id"]
                          for item, row, guess in zip(plan, rows, output, strict=True)),
                      "mismatched study order")
        return {item["number"]: (row["sha256"], guess["hypothesis"])
                for item, row, guess in zip(plan, rows, output, strict=True)}
    before = by_number(first, old_index, old_predictions)
    after = by_number(current, index, predictions)
    common = before.keys() & after.keys()
    return dict(overlap=len(common),
                same_pixels=sum(before[n][0] == after[n][0] for n in common),
                same_hypothesis=sum(before[n][1] == after[n][1] for n in common))


def validate(args):
    index_hash, tar_hash, pred_hash = EVIDENCE[args.mapping]
    report = mac.score(args.root, args.index, index_hash, args.predictions)
    proxy.require(report["predictions_sha256"] == pred_hash and set(report["arms"]) == {"stock_zero"},
                  "wrong stock prediction packet")
    answers = json.loads(proxy.checked(args.root/"sealed/proxy-key.json", 65536, mac.ANSWERS))
    first = proxy.checked(args.root/"stage/ssr-plan.json", 16384, direct.FIRST)
    plan = first if args.mapping == "origin" else direct.direct_plan(first)
    proxy.plan_entries(plan)
    index = proxy.checked(args.index, 65536, index_hash)
    measures = crops(args.crops, index, tar_hash)
    predictions = json.loads(proxy.checked(args.predictions, 8_000_000, pred_hash))["arms"]["stock_zero"]
    matrices, refs, guesses, rare = scores(answers, predictions)
    kind = np.array([r["kind"] for r in answers])
    numbers = np.array([r["number"] for r in json.loads(plan)])
    lengths = [np.array([len("".join(r)) for r in refs]), np.array(list(map(len, refs))),
               np.array(list(map(len, guesses))), np.array([r["frames"] for r in measures]),
               np.array([r["span"] for r in measures])]
    masks = dict(all=kind != "", sx=kind == "sx", si=kind == "si")
    if args.mapping == "direct":
        # The ordering discrepancy was visible on ten old clips. Test the 118
        # whose footage was absent from that first run as a separate group.
        old = [r["number"] for r in json.loads(first)]
        masks.update(new_footage=~np.isin(numbers, old), hush_report=numbers > 147)
    groups = {name: group(np.flatnonzero(mask), kind, numbers, lengths, matrices, refs, guesses, rare, measures)
              for name, mask in masks.items()}
    proxy.require(report["arms"]["stock_zero"]["all"]["errors"] == groups["all"]["tests"]["errors"]["value"],
                  "validation changed stock error count")
    agreement = None
    if args.origin_index or args.origin_predictions:
        proxy.require(args.mapping == "direct" and args.origin_index and args.origin_predictions,
                      "supply both original files with direct mapping")
        old_index = json.loads(proxy.checked(args.origin_index, 65536, direct.OLD_INDEX))
        old_preds = json.loads(proxy.checked(args.origin_predictions, 8_000_000, OLD_PRED))
        agreement = compare_origins(json.loads(first), old_index, old_preds["arms"]["stock_zero"],
                                    json.loads(plan), json.loads(index), predictions)
    return dict(study=proxy.PROXY, mapping=args.mapping, crops_sha256=tar_hash,
                origin_agreement=agreement,
                predictions_sha256=pred_hash, index_sha256=index_hash,
                hush_timing=timing_check(answers, numbers, measures) if args.mapping == "direct" else None,
                draws=DRAWS, seed=SEED, groups=groups)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--mapping", choices=("origin", "direct"), required=True)
    cli.add_argument("root", type=Path)
    for k in ("index", "crops", "predictions"):
        cli.add_argument("--"+k, type=Path, required=True)
    cli.add_argument("--origin-index", type=Path)
    cli.add_argument("--origin-predictions", type=Path)
    cli.add_argument("--output", type=Path, required=True)
    args = cli.parse_args()
    proxy.require(sys.platform == "darwin", "keep validation on Mac")
    os.umask(0o077)
    with direct.protocol() if args.mapping == "direct" else nullcontext():
        result = validate(args)
    proxy.publish(args.output, proxy.encode(result))
    print(result["study"], "diagnostic", sha256(proxy.encode(result)).hexdigest())


if __name__ == "__main__":
    main()
