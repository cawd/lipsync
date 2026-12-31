"""Reconcile public-only short_transfer and normalization results.

Use --input for the directory containing worker reports and --original
for the first, blinded session-predictions.json. The score reports contain
aggregates only. Pair on clip, resample sessions within this one person.
"""
import argparse
import json
import os
from pathlib import Path

if __package__:
    from . import short_transfer as study
else:
    import short_transfer as study

session, transfer = study.session, study.transfer
require = session.require
METHODS = ("moments", "average")


def panel(records, subset):
    scores, losses, comparisons = {}, {}, {}
    anchor = records["prior"][subset]
    groups, counts = anchor["sessions"], anchor["counts"]
    expected = {"all": (300, 2426), "short": (163, 1117)}[subset]
    require((len(groups), sum(counts)) == expected and len(set(groups)) > 1, "Wrong session cohort")
    for name, report in records.items():
        row = report[subset]
        require(row["sessions"] == groups and row["counts"] == counts, "Unpaired sessions")
        for mode in (("unique24",) if name in METHODS else transfer.SHOTS):
            score, costs = row["scores"][mode], row["errors"][mode]
            require((score["clips"], score["words"]) == expected and len(costs) == len(groups)
                    and all(type(x) is int and x >= 0 for x in costs)
                    and sum(costs) == score["errors"] and costs.count(0) == score["exact"]
                    and abs(score["wer"] - sum(costs)/sum(counts)) < 1e-9
                    and sum(score[k] for k in ("deletions", "substitutions", "insertions")) == sum(costs),
                    "Inconsistent errors")
            key = name + "_" + mode
            scores[key], losses[key] = score, costs
    contrasts = list(transfer.CONTRASTS)
    contrasts += [(k+"_unique24", "prior_unique24") for k in METHODS]
    contrasts += [("specialist_zero", "treatment_unique24"), ("specialist_unique24", "specialist_zero")]
    for name, prior in contrasts:
        before, after = losses[prior], losses[name]
        comp = session.paired.compare(groups, counts, before, after)
        for k in ("improved", "hurt"):
            comp["sessions_" + k] = comp.pop("speakers_" + k)
        comp.update(exact_gained=sum(b > 0 == a for b, a in zip(before, after)),
                    exact_lost=sum(a > 0 == b for b, a in zip(before, after)))
        comparisons[name + "_vs_" + prior] = comp
    return dict(sessions=len(set(groups)), clips=len(groups), words=sum(counts),
                scores=scores, comparisons=comparisons)


def score(folder, original, reserve):
    baseline = session.read(original, transfer.ORIGINAL)
    _, held = session.split(session.read(reserve / "index.json", transfer.INDEX))
    session.validate(baseline["predictions"], held)
    protocol = transfer.protocol(folder / "fit.json")
    reports, timing = {}, {}
    for name in study.ARMS:
        data = json.loads((folder / f"short-{name}.json").read_bytes())
        require(data["protocol"] == protocol and data["specialist"] == study.SPECIALIST
                and data["cohort"] == study.EXTRA and data["arm"] == name, "Changed model or split")
        reports[name] = data
        timing[name] = {"seconds": data["seconds"]}
    predictions = {"prior": baseline["predictions"]["unique24_raw"]}
    for name in METHODS:
        data = json.loads((folder / f"normalize-{name}.json").read_bytes())
        require(data["method"] == name and data["prior"] == session.paired.PUBLIC_PRIOR
                and data["support"] == session.SUPPORT and data["index"] == transfer.INDEX
                and data["mass"] == (.25 if name == "moments" else 0)
                and data["extra"] == study.EXTRA, "Changed normalization trial")
        reports[name] = data["scores"]
        timing[name] = {"seconds": data["seconds"], "fit_seconds": data["fit_seconds"]}
        predictions[name] = data["predictions"]
    session.validate(predictions, held, keys=("prior", *METHODS))
    refs, short = session.reference_sets(reserve, held)
    def compare(mask):
        return session.summarize(held, refs, predictions, mask, keys=tuple(predictions),
                                 contrasts=[(k, "prior") for k in METHODS])
    return dict(protocol=protocol, speaker_count=1, cohort=study.EXTRA, specialist=study.SPECIALIST,
                all=panel(reports, "all"), short=panel(reports, "short"), timing=timing,
                previous_200=compare(list(range(200))), previous_42=compare(short))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    for arg in ("input", "original", "reserve", "output"):
        cli.add_argument("--" + arg, type=Path, required=True)
    args = cli.parse_args()
    os.umask(0o077)
    output = score(args.input, args.original, args.reserve)
    with args.output.open("xb") as f:
        f.write(session.encode(output))
    print("Verified public results", session.paired.digest(args.output))
