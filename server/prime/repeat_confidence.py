"""Public development study of a two-feature repeat decision.

Run with python3 server/prime/repeat_confidence.py server/data/prime-pilot/memory
No fitted values are installed. A match means the recorded *prompt* agreed.
There is no independent transcript verifying what the speaker actually mouthed.
"""

import argparse
from collections import Counter
from dataclasses import asdict, dataclass
import hashlib
import json
import math
from pathlib import Path

if __package__:
    from . import memory_gate as gate, open_memory as study
else:
    import memory_gate as gate
    import open_memory as study


# SHA-256 of the 368 id -> reference pairs in the public VALID development
# projection, serialized with sorted keys and compact separators. The cached
# example for each prompt supplies the same reference for its later takes.
DEV_REFERENCES = "a6afa9a443971bd18c4469b29a0db6d49d5d94f69317be15a9682f0491dd9067"


def development(cache):
    """Reconstruct and check only the development prompts for scoring and fitting."""
    if set(cache) != {str(u) for u in study.DEVELOPMENT}:
        raise ValueError("Expected development speakers only")
    references = {}
    queries = []
    for speaker, batch in sorted(cache.items()):
        prefix = f"liptype_p{int(speaker):02d}_"
        if any(not key.startswith(prefix) for key in batch["samples"]):
            raise ValueError("Mixed speaker library")
        library = dict(zip(batch["samples"], batch["phrases"], strict=True))
        prompts = {key.rsplit("_", 1)[0]: text for key, text in library.items()}
        if len(prompts) != len(batch["samples"]):
            raise ValueError("Ambiguous development library")
        references.update(library)
        bank = {k: batch[k] for k in ("phrases", "pieces", "lengths")}
        for q in batch["queries"]:
            key = q["id"]
            if not key.startswith(prefix) or key in references:
                raise ValueError("Duplicate or unpaired development query")
            target = prompts[key.rsplit("_", 1)[0]]
            references[key] = target
            # Neither identifiers nor reference labels enter candidate scoring.
            signals = {k: q[k] for k in ("paths", "frames", "similarity", "ctc", "peaks")}
            entries = gate.evidence(bank, signals)
            queries.append((int(speaker), target, q["paths"], entries))
    projection = json.dumps(references, sort_keys=True, separators=(",", ":")).encode()
    if len(queries) != 234 or hashlib.sha256(projection).hexdigest() != DEV_REFERENCES:
        raise ValueError("Changed development references")
    return queries


def eligible(rows):
    """Keep the existing protections for numbers, negation and minimal pairs."""
    if len(rows) < 2:
        return False
    r = rows[0]
    return (r.agrees and not r.fragile and r.ratio >= .68 and r.duration >= 24
            and 3 <= r.length <= 24)


def extension(rows):
    # Small libraries have unreliable runner-up margins. Preserve the old
    # decision there. Cap CTC cost at the existing suggestion limit.
    return (len(rows) >= 6 and eligible(rows) and rows[0].sim >= .48
            and rows[0].sim - rows[1].sim >= .055 and rows[0].cost <= 6)


def heuristic(rows):
    """Fixed comparison using the existing strong-lead and suggestion cutoffs."""
    current = gate.recover(rows)
    if current or not extension(rows):
        return current
    if rows[0].sim - rows[1].sim >= .125:
        return rows[0]


def features(rows):
    """Only the DTW lead and the winner's per-piece CTC excess over frame peaks."""
    lead = rows[0].sim - rows[1].sim
    return (1., (lead - .08) / .08, (5 - min(11., rows[0].cost)) / 2)


def examples(queries):
    for _, target, _, entries in queries:
        rows = gate.ranked(entries)
        if eligible(rows) and rows[0].text == target:
            yield features(rows), 1
        # Recompute the nearest rival after removing the target. The scorer
        # receives exactly the same type of evidence in both conditions.
        absent = [r for r in rows if r.text != target]
        if eligible(absent):
            yield features(absent), 0


def dot(weights, x):
    return sum(w * v for w, v in zip(weights, x, strict=True))


@dataclass(frozen=True)
class Confidence:
    weights: tuple[float, float, float]
    cutoff: float

    def __call__(self, rows):
        current = gate.recover(rows)
        if current or not extension(rows):
            return current
        if dot(self.weights, features(rows)) >= self.cutoff:
            return rows[0]


def fit(queries):
    """Unit L2-regularized logistic fit. The logit is a score, not a probability."""
    pairs = list(examples(queries))
    if {y for _, y in pairs} != {0, 1}:
        raise ValueError("Need both repeat and absent examples")
    weights = (0., 0., 0.)
    for _ in range(20):
        # Newton update on just three coefficients. Unit L2 ensures the
        # Hessian is positive definite even on a separable speaker fold.
        system = [[float(i == j) for j in range(3)] + [-weights[i]] for i in range(3)]
        for x, y in pairs:
            p = 1 / (1 + math.exp(-dot(weights, x)))
            for i in range(3):
                system[i][3] += (y - p) * x[i]
                for j in range(3):
                    system[i][j] += p * (1 - p) * x[i] * x[j]
        for i in range(3):
            pivot = system[i][i]
            system[i] = [v / pivot for v in system[i]]
            for j in range(3):
                if i != j:
                    system[j] = [a - system[j][i] * b for a, b in zip(system[j], system[i])]
        step = [row[-1] for row in system]
        weights = tuple(a + b for a, b in zip(weights, step))
        if max(map(abs, step)) < 1e-6:
            break
    # Calibrate on this training fold's absent examples only. No control or
    # left-out speaker contributes to the cutoff. Keep a minimum score floor.
    worst = max(dot(weights, x) for x, y in pairs if not y)
    return Confidence(weights, max(1.5, worst + .25))


def cross_validate(queries):
    totals = Counter()
    folds = {}
    for speaker in sorted({row[0] for row in queries}):
        model = fit([row for row in queries if row[0] != speaker])
        held = [row for row in queries if row[0] == speaker]
        stats = gate.metrics(held, model)
        totals.update(stats)
        folds[speaker] = dict(model=asdict(model), counts=stats)
    return dict(totals), folds


def exposure(rows):
    """Count actual opportunities for the new decision after common guards."""
    return dict(trials=1, six_or_more=int(len(rows) >= 6),
                reached_score=int(extension(rows) and gate.recover(rows) is None))


def evaluate(folder, reader):
    if reader not in ("stock", "mixed"):
        raise ValueError("Unknown public reader")
    queries = development(json.loads((folder / f"memory-{reader}-dev.json").read_bytes()))
    counts, folds = cross_validate(queries)
    model = fit(queries)
    absent, unrelated = Counter(), Counter()
    for _, target, _, entries in queries:
        absent.update(exposure(gate.ranked([r for r in entries if r.text != target])))

    def measured(rows):
        unrelated.update(exposure(rows))
        return model(rows)

    policies = {"existing": gate.recover, "fixed": heuristic, "learned": measured}
    results = {}
    for name, policy in policies.items():
        results[name] = {
            "development": counts if name == "learned" else gate.metrics(queries, policy),
            # The final development fit is only scored on unrelated controls.
            "unrelated": gate.controls(folder / f"negatives-{reader}.json", policy),
        }
    return dict(results=results, held_speakers=folds, development_fit=asdict(model),
                exposure=dict(absent=absent, unrelated=unrelated))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    print(json.dumps({reader: evaluate(args.folder, reader) for reader in ("stock", "mixed")}, indent=2))
