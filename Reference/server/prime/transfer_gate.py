"""Freeze the strongest public transfer run before rechecking public tests.

Only a strict improvement in word errors with no drop in exact matches
qualifies. Compare paired transfer to its fixed-pass control separately.
No access to local clips and no app installation.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

if __package__:
    from .pooled_gate import select, digest
    from .pooled_study import TRANSFER, SPLIT, ROOT, PUBLIC_PRIOR
else:
    from pooled_gate import select, digest
    from pooled_study import TRANSFER, SPLIT, ROOT, PUBLIC_PRIOR


def shortlist(folder):
    report = json.loads((folder / "paired-report.json").read_bytes())
    if report["dataset_sha256"] != SPLIT or report["beam"] != 6 or report["speakers"] != 12:
        raise ValueError("Incomplete fixed-pass report")
    comparison = report["models"]
    prior = comparison["prior"]
    if (prior["sha256"], prior["errors"], prior["exact"]) != (PUBLIC_PRIOR, 435, 5):
        raise ValueError("Unexpected control score")
    rows = []
    for name in TRANSFER:
        if name in ("paired", "selfview"):
            # Precommitted fixed pass, independent of the greedy screen.
            row = comparison[name]
            if row["epoch"] != 5 or row["words"] != 761 or row["clips"] != 97:
                raise ValueError("Wrong fixed-pass cohort")
            if row["errors"] >= comparison["continue"]["errors"]:
                continue
            rows.append(dict(key=name, epoch=5, errors=row["errors"], exact=row["exact"],
                             sha256=row["sha256"]))
        else:
            rows.append(select(folder, [name], baseline=435))
    eligible = [item for item in rows if item["errors"] < prior["errors"] and item["exact"] >= prior["exact"]]
    return min(eligible, key=lambda x: (x["errors"], -x["exact"], x["key"]), default=None)


def freeze():
    winner = shortlist(Path("."))
    if winner:
        path = Path(winner["key"]) / ("epoch-%03d.pt" % winner["epoch"])
        sha = digest(path)
        if winner.get("sha256", sha) != sha:
            raise ValueError("Fixed-pass packet changed")
        winner.update(path=str(path), sha256=sha)
    with open("transfer-selection.json", "x") as out:
        json.dump(dict(winner=winner), out)
    print(json.dumps(dict(winner=winner)), flush=True)


def check():
    winner = json.loads(Path("transfer-selection.json").read_text())["winner"]
    if winner is None:
        return
    if (winner["key"] not in TRANSFER or winner["epoch"] not in range(1, 6)
            or winner["path"] != f"{winner['key']}/epoch-{winner['epoch']:03d}.pt"
            or digest(Path(winner["path"])) != winner["sha256"]):
        raise ValueError("Candidate changed")
    for script, extra, name in [
        ("attention_eval", ["--base", "base.pth", "--data", "test", "--width", "6", "--batch-size", "6"], "tal"),
        ("liptype_score", [], "liptype")
    ]:
        target = Path("transfer-" + name + ".jsonl")
        if target.exists():
            raise FileExistsError(target)
        cmd = [sys.executable, "-Bu", str(ROOT / (script+".py")), "--public-data-only",
               "--checkpoint", winner["path"], *extra]
        with target.with_suffix(".partial").open("w") as out:
            subprocess.run(cmd, stdout=out, check=True)
        target.with_suffix(".partial").rename(target)


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("action", choices=["freeze", "check"])
    args = cli.parse_args()
    (freeze if args.action == "freeze" else check)()
