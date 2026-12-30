"""Explain public development errors without reading test predictions or using labels for training."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path

if __package__:
    from . import paired_report as paired
else:
    import paired_report as paired

words = paired.beam.ev.words


def word_misses(ref, hyp):
    """Return missed reference indices and insertion count with diagonal tie preference."""
    rows = [list(range(len(hyp)+1))]
    for i, token in enumerate(ref, 1):
        prev = rows[-1]
        row = [i]
        for j, guess in enumerate(hyp, 1):
            row.append(min(prev[j-1]+(guess != token), row[-1]+1, prev[j]+1))
        rows.append(row)
    i, j, extra, missed = len(ref), len(hyp), 0, []
    while i or j:
        cost = rows[i][j]
        if i and j and cost == rows[i-1][j-1] + (ref[i-1] != hyp[j-1]):
            if ref[i-1] != hyp[j-1]:
                missed.append(i-1)
            i, j = i-1, j-1
        elif i and cost == rows[i-1][j]+1:
            missed.append(i-1)
            i -= 1
        else:
            extra += 1
            j -= 1
    return set(missed), extra


def manifest(folder, expected):
    digest = hashlib.sha256()
    rows = json.loads((folder/"manifest.json").read_bytes())
    for r in rows:
        paired.speaker(r["id"])
        path = folder/(r["id"] + ".gray")
        digest.update(bytes.fromhex(paired.digest(path)) + hashlib.sha256(r["reference"].encode()).digest())
    if digest.hexdigest() != expected:
        raise ValueError("Changed public manifest or videos")
    return rows


def analyze(train, dev, preds):
    predicted = {r["id"]: r["text"] for r in preds}
    if len(predicted) != len(preds) or set(predicted) != {r["id"] for r in dev}:
        raise ValueError("Unpaired predictions")
    counts = Counter(w for r in train for w in words(r["reference"]))
    bins = {k: Counter(total=0, missed=0) for k in ("absent", "one_to_four", "five_plus")}
    total = Counter()
    people = {}
    for row in dev:
        key = row["id"]
        ref, hyp = words(row["reference"]), words(predicted[key])
        missed, extra = word_misses(ref, hyp)
        errors = len(missed)+extra
        if errors != paired.beam.ev.word_errors(row["reference"], predicted[key]):
            raise ValueError("Alignment error")
        stats = dict(errors=errors, words=len(ref), insertions=extra, exact=int(not errors))
        total.update(stats)
        people.setdefault(paired.speaker(key), Counter()).update(stats)
        for i, token in enumerate(ref):
            n = counts[token]
            bucket = "absent" if not n else "one_to_four" if n < 5 else "five_plus"
            bins[bucket].update(total=1, missed=int(i in missed))
    return dict(total=total, reference_words=bins,
                speaker_wer=sorted(round(v["errors"]/v["words"], 4) for v in people.values()))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.parse_args()
    train = manifest(Path("train"), paired.TRAIN)
    dev = manifest(Path("dev"), paired.SPLIT)
    print(json.dumps({k: analyze(train, dev, json.loads(Path(k+".pred").read_bytes()))
                      for k in ("prior", "projection", "pixels", "camera")}))
