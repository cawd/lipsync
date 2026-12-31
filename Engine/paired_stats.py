"""Compare gated word edits from a local comparison.json without opening images.

Run python paired_stats.py runs/pilot/manifest.jsonl. Negative differences favor
the first method. Intervals reflect phrase sampling within this session only.
"""
import argparse
import json
from pathlib import Path

import numpy as np

from evaluate import load_manifest, words


def paired_stats(first, second, lengths, *, samples=20_000, seed=0):
    """Paired phrase bootstrap of corpus WER difference in percentage points.

    Each draw samples whole phrases with replacement. Both methods share the
    same draw, including its total reference word count. Exclude idle actions.
    """
    if not first or first.keys() != second.keys() or not first.keys() <= lengths.keys():
        raise ValueError("Expected nonempty matched phrase IDs with known word counts")
    keys = sorted(first)
    if any(type(values[k]) is not int or values[k] < minimum for k in keys
           for values, minimum in ((first, 0), (second, 0), (lengths, 1))):
        raise ValueError("Invalid edit or word count")
    counts = np.array([lengths[k] for k in keys])
    delta = np.array([first[k] - second[k] for k in keys])
    rng = np.random.default_rng(seed)
    draws = rng.integers(len(keys), size=(samples, len(keys)))
    change = 100 * delta[draws].sum(axis=1) / counts[draws].sum(axis=1)
    return dict(phrases=len(keys), words=int(counts.sum()), delta_edits=int(delta.sum()),
                delta_pp=round(float(100 * delta.sum() / counts.sum()), 2),
                ci95_pp=np.percentile(change, [2.5, 97.5]).round(2).tolist(),
                wins=int((delta < 0).sum()), ties=int((delta == 0).sum()),
                losses=int((delta > 0).sum()))


def analyze(report, rows):
    lengths = {r["id"]: len(words(r["reference"])) for r in rows if r["mode"] == "silent"}
    q4, q8 = report["4"], report["8"]
    if any(q["mesh_all"]["word_edits"].keys() != lengths.keys() for q in (q4, q8)):
        raise ValueError("Manifest and mesh scores do not match")
    comparisons = {
        "mesh_4_minus_8": (q4["mesh_all"], q8["mesh_all"]),
        "rgb_4_minus_8": (q4["rgb_paired"], q8["rgb_paired"]),
        "4_mesh_minus_rgb": (q4["mesh_paired"], q4["rgb_paired"]),
        "8_mesh_minus_rgb": (q8["mesh_paired"], q8["rgb_paired"]),
    }
    if "refined" in q4:
        comparisons["refined_minus_single_pass"] = (q4["refined"], q4["mesh_all"])
    return {name: paired_stats(a["word_edits"], b["word_edits"], lengths)
            if a["word_edits"] or b["word_edits"] else None
            for name, (a, b) in comparisons.items()}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    name = "comparison.json" if args.manifest.name == "manifest.jsonl" else args.manifest.stem + "-comparison.json"
    report = json.loads(args.manifest.with_name(name).read_text())
    print(json.dumps(analyze(report, load_manifest(args.manifest)), indent=2))
