"""Cross-utterance negative controls using the pinned, new public short clips.

From the same worker as conversation_study, with the ORIGINAL mixed reader
and without reading the fitted packets:
    python -Bu prime/conversation_controls.py --public-data-only

Every item is a unique phrase. Each recording is a query once, with 150
different messages from the same speaker available as a source of distractors.
The alternate splits are generated before scoring and held fixed. Estimates
from nested libraries or multiple overlapping challenges are correlated.
"""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path

if __package__:
    from . import open_memory, memory_gate as gate, repeat_confidence as confidence
else:
    import open_memory
    import memory_gate as gate
    import repeat_confidence as confidence


def split(rows):
    if len(rows) != 300 or len({x["id"] for x in rows}) != 300 or len({
            tuple(gate.words(x["reference"])) for x in rows}) != 300:
        raise ValueError("Expected 300 distinct public training prompts")
    ids = sorted((r["id"] for r in rows), key=lambda s: hashlib.sha256(s.encode()).digest())
    return ids[::2], ids[1::2]


def check(library, queries, batch):
    if (set(library) & set(queries) or batch["samples"] != library
            or [q["id"] for q in batch["queries"]] != queries):
        raise ValueError("Contaminated control data")
    totals = {k: Counter() for k in ("8", "24", "96", "nearest_with_five")}
    for q in batch["queries"]:
        entries = gate.evidence(batch, q)
        for name, row in totals.items():
            if name == "nearest_with_five":
                # Stress case. Include the closest wrong phrase, remove
                # all strong rivals and keep the five most distant matches.
                order = gate.ranked(entries)
                current = order[:1] + order[-5:] if len(order) >= 6 else order
            else:
                current = gate.ranked(entries[:int(name)])
            previous, match = gate.recover(current), confidence.heuristic(current)
            row.update(trials=1, library_large_enough=int(len(current) >= 6),
                       similarity_passed=int(bool(current) and current[0].sim >= .48),
                       eligible=int(confidence.extension(current)), old=int(previous is not None),
                       candidate=int(match is not None), added=int(match is not None and previous is None),
                       offered=int(gate.recover(current, offer=True) is not None))
    return totals


def population(folder, count):
    """The later check excludes entire sessions used for the first audit."""
    if count not in (300, 624):
        raise ValueError("Unregistered control cohort")
    rows = json.loads((folder / "manifest.json").read_bytes())
    if len(rows) != count:
        raise ValueError("Incomplete control cohort")
    if count == 624:
        first = json.loads(Path("conversation/manifest.json").read_bytes())
        if rows[:300] != first:
            raise ValueError("Changed first sample")
        def sessions(subset):
            return {int(row["id"].split("_")[1]) // 50 for row in subset}
        if sessions(first) & sessions(rows[-300:]):
            raise ValueError("Overlapping sessions")
    return rows[-300:]


def experiment(continued):
    import torch
    import conversation_study as study
    torch.set_num_threads(1)
    folder = Path("continued" if continued else "conversation")
    summary = study.verified_pack()
    if continued:
        import conversation_pack as pack
        summary = pack.verify(study.ft.public_path(folder), pack.read_plan(Path("plan.json"))["sessions"], 624)
    rows = population(folder, 624 if continued else 300)
    a, b = split(rows)
    labels = {r["id"]: r["reference"] for r in rows}
    meta = {}
    for key in labels:
        path = folder / (key + ".gray")
        meta[key] = dict(sha256=open_memory.digest(path), frames=path.stat().st_size // 7744)
    model, _ = study.prior_reader()
    model.video.eval().requires_grad_(False)
    with torch.inference_mode():
        results = {}
        for library, queries in ((a, b), (b, a)):
            batch = open_memory.one_person(model, folder, meta, library, queries, [labels[k] for k in library])
            for key, counts in check(library, queries, batch).items():
                results.setdefault(key, Counter()).update(counts)
            print("Blind negative fold complete", len(queries), flush=True)
    return dict(source=summary["dataset_sha256"], reader=open_memory.PRIOR, later_sessions=continued,
                libraries=results)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", action="store_true", required=True)
    parser.add_argument("--continued", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    report = experiment(args.continued)
    with Path("later-negatives.json" if args.continued else "short-negatives.json").open("x") as f:
        json.dump(report, f, allow_nan=False)
    print(json.dumps(report["libraries"]), flush=True)
