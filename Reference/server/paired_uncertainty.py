"""Paired 95% bootstrap intervals, conditional on the evaluated corpus mix.

Run from the checkout with server/.venv/bin/python server/paired_uncertainty.py.
Only committed pairs from eval5k.restore() are scored. No clips are decoded and
no transcripts or per-example results leave this process. The report on stdout
is provisional until both models have completed all 5,000 recordings.

Each draw resamples clusters with replacement within each source. Both models
and both cleanup stages use exactly the same draw. Recompute each source's
word-weighted error rate, then retain its original share of all reference
words. This conditions the pooled estimate on the benchmark composition.
"""
import argparse
from collections import defaultdict
import json
import random
import re

import eval5k


UNITS = {
    'tal': 'speaker across all sessions',
    'acted': 'actor',
    'soni': 'recording session within one speaker',
    'wild': 'clip (no speaker or source-video metadata)',
}
CONTRASTS = {'base_to_personal_clean': (0, 1), 'personal_raw_to_clean': (2, 1)}


def cluster(group, key):
    """Use stable IDs from the released input manifests, never transcript text."""
    if group == 'wild':
        return key
    if group == 'tal':
        if key.startswith('TaL1_day'):
            return 'TaL1'
        match = re.fullmatch(r'TaL80_(\d+[mf][a-z])_\d+_x?sil', key)
        if match:
            return match[1]
    if group == 'acted':
        match = re.fullmatch(r'(\d{4})_\w+', key)
        if match:
            return match[1]
    if group == 'soni':
        match = re.fullmatch(r'test_(\d+)', key)
        if match:
            # The silent_eval source has 50 consecutive utterances per session.
            return int(match[1]) // 50 + 1
    raise ValueError('Unrecognized source or clip ID. Check cluster metadata.')


def verify_inputs(rows, source):
    """Check membership and frame identities without reading any personal files."""
    for group in {r['group'] for r in rows}:
        if group not in UNITS:
            raise ValueError('Unknown corpus')
        folder = source / group
        manifest = folder / 'manifest.json'
        if not manifest.exists():
            manifest = folder / 'ready.json'
        ids = {item['id'] for item in json.loads(manifest.read_bytes())}
        if any(r['id'] not in ids for r in rows if r['group'] == group):
            raise ValueError('Scored clip is missing from its input manifest')
    # Unlike a sequential partial run, a selected set can have specified hashes.
    selection = source.parent / 'selection.json'
    if selection.exists():
        expected = {(r['group'], r['id']): (r['sha256'], r['words'])
                    for r in json.loads(selection.read_bytes())['inputs']}
        if any(expected.get((r['group'], r['id'])) != (r['hash'], r['words']) for r in rows):
            raise ValueError('Scores differ from the frozen cohort')


def interval(samples):
    ordered = sorted(samples)

    def percentile(q):
        pos = (len(ordered) - 1) * q
        low = int(pos)
        return round(ordered[low] + (ordered[low + 1] - ordered[low]) * (pos - low), 4)

    return [percentile(.025), percentile(.975)]


def summary(totals, draws, estimable):
    clips, words, *errors = totals
    out = dict(clips=clips, words=words)
    for (name, (a, b)), samples in zip(CONTRASTS.items(), draws, strict=True):
        out[name] = dict(beforeErrors=errors[a], afterErrors=errors[b],
                         deltaErrors=errors[b] - errors[a],
                         deltaPP=round(100 * (errors[b] - errors[a]) / words, 4),
                         ci95PP=interval(samples) if estimable else None)
    return out


def report(rows, replicates=4000, seed=42):
    if not rows or replicates < 2:
        raise ValueError('Need paired scores and at least two bootstrap draws')
    totals = [0] * 5
    strata = defaultdict(dict)
    seen = set()
    for row in rows:
        group, key = row['group'], row['id']
        if (group, key) in seen:
            raise ValueError('Duplicate clip ID')
        seen.add((group, key))
        values = (1, row['words'], row['base']['cleanErrors'],
                  row['personal']['cleanErrors'], row['personal']['errors'])
        if not all(type(n) is int and n >= 0 for n in values) or values[1] == 0:
            raise ValueError('Invalid word or error counts')
        part = strata[group].setdefault(cluster(group, key), [0] * 5)
        for i, value in enumerate(values):
            part[i] += value
            totals[i] += value

    groups = {}
    rng = random.Random(seed)
    pooled = [[0.] * replicates for _ in CONTRASTS]
    for group in sorted(strata):
        records = list(strata[group].values())
        subtotal = [sum(column) for column in zip(*records)]
        share = subtotal[1] / totals[1]
        pairs = [(w, clean - base, clean - raw) for _, w, base, clean, raw in records]
        draws = [[], []]
        for trial in range(replicates):
            words = model_delta = cleanup_delta = 0
            for w, m, c in rng.choices(pairs, k=len(pairs)):
                words += w
                model_delta += m
                cleanup_delta += c
            for i, delta in enumerate((model_delta, cleanup_delta)):
                diff = 100 * delta / words
                draws[i].append(diff)
                pooled[i][trial] += share * diff
        groups[group] = dict(name=eval5k.GROUPS[group], clusters=len(pairs), unit=UNITS[group],
                             **summary(subtotal, draws, len(pairs) > 1))
    return dict(target=eval5k.TARGET, provisional=len(rows) != eval5k.TARGET,
                method='Paired stratified cluster bootstrap, fixed observed word shares, 95% percentile intervals',
                direction='After minus before in WER percentage points. Negative means fewer word errors.',
                limitations=[
                    'Partial checkpoints are order-dependent. Repeated checks are exploratory.',
                    'WildVSR lacks speaker and video IDs. Correlated clips can narrow intervals.',
                    'TaL and CREMA-D repeat some prompts across speakers. Small cluster counts limit precision.',
                    'SoniSpeech reflects different sessions of one person, without speaker-level generalization.',
                    'Single-cluster strata have no individual interval and stay fixed in pooled draws.',
                    'A zero-width interval from identical observed changes does not establish equivalence.',
                    'The public benchmark cannot estimate accuracy for the personal user.',
                ],
                seed=seed, replicates=replicates,
                overall=summary(totals, pooled, any(g['clusters'] > 1 for g in groups.values())),
                groups=groups)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--replicates', type=int, default=4000)
    parser.add_argument('--seed', type=int, default=42)
    args = parser.parse_args()
    rows = eval5k.restore()
    if not rows:
        parser.error('No completed paired batches yet.')
    verify_inputs(rows, eval5k.WORK / 'inputs')
    print(json.dumps(report(rows, args.replicates, args.seed), indent=2))
