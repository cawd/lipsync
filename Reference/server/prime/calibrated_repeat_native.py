"""Public LipType development replay for the isolated signed Quick study binary.

From server, with the Mac benchmark build in DerivedData:
    .venv/bin/python -B prime/calibrated_repeat_native.py --public-data-only \
        --phone /tmp/ls5k/frontier/liptype --mode sparse

Optional independent runs use --mode full or --mode topics. These reuse the
recordings. Never combine their denominators. Uses the existing --memory-study
benchmark. Each worker gets numbered, blinded queries and the selected library.
Only aggregate counts leave this process. No vocabulary or correction store.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
import math
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
from tempfile import TemporaryDirectory

if __package__:
    from . import calibrated_repeat as study, native_memory as native
else:
    import calibrated_repeat as study
    import native_memory as native

require = study.require
SIZES = {1: (24, 40, 6, 12), 3: (60, 120, 15, 30), 4: (37, 68, 9, 18),
         10: (12, 6, 3, 1), 12: (1, 0, 0, 0)}
TOPICS = {(1, "v10"): (3, 40), (3, "v07"): (30, 60), (3, "v10"): (30, 60),
          (4, "v07"): (18, 34), (4, "v10"): (19, 34)}
EXPECTED = {"sparse": (61, 173), "full": (234, 0), "topics": (0, 228)}


def plan(refs, groups, mode):
    """User 12 has no later take. User 10 has only one topic."""
    require(mode in EXPECTED and set(groups) == set(SIZES), "Unexpected development group")
    batches = []
    for user, (size, n, quarter, hits) in SIZES.items():
        samples, queries = groups[user]
        require((len(samples), len(queries)) == (size, n), "Changed development counts")
        if not n:
            continue
        if mode == "topics":
            for (speaker, topic), (count, tests) in TOPICS.items():
                if user != speaker:
                    continue
                library = [k for k in samples if k.split("_")[2] != topic]
                held = [k for k in queries if k.split("_")[2] == topic]
                require((len(library), len(held)) == (count, tests), "Missing topic controls")
                batches.append((f"{user}-{topic}", library, held, 0))
        elif mode == "sparse":
            library = [samples[i] for i in study.sparse(samples)]
            require(len(library) == quarter and 0 < hits < n, "Empty sparse class")
            batches.append((str(user), library, queries, hits))
        else:
            batches.append((str(user), samples, queries, n))
    for _, library, queries, hits in batches:
        words = study.gate.words
        labels = {tuple(words(refs[k])) for k in library}
        require(0 < len(labels) == len(library) <= 96 and not set(library).intersection(queries),
                "Missing, repeated or leaking enrollment")
        require(sum(tuple(words(refs[k])) in labels for k in queries) == hits,
                "Mismatched development prompt classes")
    observed = (sum(n for _,_,_,n in batches), sum(len(q)-n for _,_,q,n in batches))
    require(observed == EXPECTED[mode], "Incomplete trial plan")
    return batches


def benchmark(folder, inventory, samples, labels, queries):
    require(len(samples) == len(labels) and samples and queries, "Missing library or queries")
    with TemporaryDirectory() as tmp:
        path = Path(tmp)
        manifest = []
        for i, key in enumerate(samples + queries):
            # Validate development identity, digest and frame count before
            # writing a numbered copy. No links to the surrounding dataset.
            pixels = study.load(folder, key, inventory)
            (path / f"{i}.gray").write_bytes(pixels.tobytes())
            enrolled = i < len(samples)
            manifest.append(dict(index=i, beams=[], enrollment=enrolled,
                                 phrase=labels[i] if enrolled else ""))
        (path / "repeat.json").write_text(json.dumps(manifest, allow_nan=False))
        return native.run(path, "Quick", len(samples), len(queries))


def score(labels, targets, results, hits):
    """An unoffered option is never a hit. Keep omission tests separate."""
    n = len(labels)
    require(n and targets and len(results) == len(targets), "Incomplete replay")
    repeat, unsaved, removed = Counter(), Counter(), Counter()
    for i, (target, row) in enumerate(zip(targets, results, strict=True), n):
        require(row["index"] == i and len(row["removing"]) == n and row["beams"]
                and all(type(b) is str for b in row["beams"]), "Invalid native result")
        choices = [row[k] for k in ("legacy", "automatic", "manual", "nearest")]
        require(all(type(v) is int and -1 <= v < n for v in choices + row["removing"])
                and all(v != j for j,v in enumerate(row["removing"]))
                and min(row["automatic"], row["manual"]) < 0, "Impossible native choice")
        stats = native.score(labels, [target], [row])
        stats.pop("negative")
        top = row["beams"][0]
        reference_marks = study.gate.markers(target)
        stats["raw_marker_mismatch"] += int(study.gate.markers(top) != reference_marks)
        for key in ("automatic", "manual"):
            pick = row[key]
            marks = study.gate.markers(labels[pick]) if pick >= 0 else None
            stats[key+"_marker_wrong"] += int(pick >= 0 and marks != reference_marks)
            stats[key+"_marker_changed"] += int(pick >= 0 and marks != study.gate.markers(top))
            stats[key+"_context_flags"] += int(pick >= 0 and any(study.shortened(labels[pick], b) for b in row["beams"]))
        if target in labels:
            repeat.update(stats)
            pick = row["removing"][labels.index(target)]
            removed.update(queries=1, false_matches=int(pick >= 0))
        else:
            unsaved.update(stats)
    require((repeat["queries"], unsaved["queries"]) == (hits, len(targets) - hits),
            "Empty or misclassified query class")
    return {key: value for key,value in (("repeats",repeat), ("unsaved",unsaved), ("removed",removed))
            if value["queries"]}


def run(folder, mode):
    require(folder.is_dir() and not folder.is_symlink(), "Expected public LipType directory")
    refs, inventory, groups = study.source.phone(folder, "dev")
    batches = plan(refs, groups, mode)
    app = native.repeat.APP
    native.repeat.verify(app / "Resources/MacReader.safetensors", native.repeat.MODEL)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(app.parent)], check=True)
    binary = app / "MacOS/LipSync"
    digest = sha256(binary.read_bytes()).hexdigest()
    totals, strata, timing = {}, {}, []
    for name, samples, queries, hits in batches:
        labels = [refs[k] for k in samples]
        results = benchmark(folder, inventory, samples, labels, queries)
        counts = score(labels, [refs[k] for k in queries], results, hits)
        for group, values in counts.items():
            totals.setdefault(group, Counter()).update(values)
        strata[name] = dict(saved=len(labels), **counts)
        timing.extend(r["matchMS"] for r in results[1:])
        print("Completed", name, len(queries), file=sys.stderr, flush=True)
    require(timing and all(type(t) in (int,float) and math.isfinite(t) and t >= 0 for t in timing),
            "Incomplete timings")
    require(sha256(binary.read_bytes()).hexdigest() == digest, "Binary changed during replay")
    return dict(split="dev", corpus="LipType", mode=mode, reader="Quick", binary_sha256=digest,
                totals=totals, strata=strata, match_ms_after_first=dict(n=len(timing), median=median(timing)),
                excluded_no_queries=1, excluded_no_second_topic=int(mode == "topics"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", action="store_true", required=True)
    parser.add_argument("--phone", type=Path, required=True)
    parser.add_argument("--mode", required=True, choices=tuple(EXPECTED))
    args = parser.parse_args()
    os.umask(0o077)
    print(json.dumps(run(args.phone, args.mode), allow_nan=False, indent=2))
