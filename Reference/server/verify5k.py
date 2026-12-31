"""Verify the selected input snapshot and independently rescore saved hypotheses."""
import argparse
import json
import os
import re

from archive_benchmark import audit
from eval5k import WORK, MODELS, GROUPS, TARGET, MEASURES, digest, restore, summarize
from progress import save


def distance(reference, prediction):
    # Independent full matrix to check the production scorer's rolling rows.
    a, b = [re.findall(r"\w+", s.casefold()) for s in (reference, prediction)]
    matrix = [list(range(len(b)+1))] + [[i] + [0]*len(b) for i in range(1,len(a)+1)]
    for i, left in enumerate(a, start=1):
        for j, right in enumerate(b, start=1):
            matrix[i][j] = min(matrix[i-1][j]+1, matrix[i][j-1]+1,
                               matrix[i-1][j-1]+(left != right))
    return matrix[-1][-1]


def verify_row(row, expected, reference):
    if (row["group"], row["id"], row["hash"], row["words"]) != (
            expected["group"], expected["id"], expected["sha256"], expected["words"]):
        raise ValueError("Input identity or length mismatch")
    for name in MODELS:
        result = row[name]
        beams = result["beams"]
        if not isinstance(beams, list) or len(beams) > 3:
            raise ValueError("Invalid candidate list")
        values = [distance(reference, text) for text in beams or [""]]
        raw = values[0]
        clean = distance(reference, result["clean"])
        metrics = dict(errors=raw, exact=int(raw==0), cleanErrors=clean, cleanExact=int(clean==0),
                       best3=min(values), helped=int(clean<raw), hurt=int(clean>raw), empty=int(not beams))
        if any(result[key] != value for key, value in metrics.items()):
            raise ValueError(f"Metrics mismatch for {name} on {row['group']} {row['id']}")


def verify(partial=False):
    root = WORK/"inputs"
    selection = WORK/"selection.json"
    snapshot = json.loads(selection.read_bytes())
    if audit(root) != snapshot:
        raise ValueError("Snapshot or reference changed since archive")
    frozen = json.loads((WORK/"frozen.json").read_bytes())
    for name in MODELS:
        path = WORK/(name + ".bin")
        if digest(path) != frozen[str(path)]:
            raise ValueError("Changed projection")
    rows = restore()
    if len(rows) != TARGET and not partial:
        raise ValueError(f"Only {len(rows)} of {TARGET} paired recordings")
    references = {(g, x["id"]): x["reference"] for g in GROUPS
                  for x in json.loads((root/g/"manifest.json").read_bytes())}
    expected = {item["sha256"]:item for item in snapshot["inputs"]}
    for row in rows:
        verify_row(row, expected[row["hash"]], references[(row["group"],row["id"])])
    totals = {model: {metric: sum(r[model][metric] for r in rows) for metric in MEASURES}
              for model in MODELS}
    report = dict(paired=len(rows), words=sum(r["words"] for r in rows), groups=summarize(rows),
                  totals=totals, selectionSHA256=digest(selection), modelsSHA256=digest(WORK/"frozen.json"))
    if len(rows) == TARGET:
        save(WORK/"verified.json", json.dumps(report))
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--partial", action="store_true")
    os.umask(0o077)
    print(json.dumps(verify(parser.parse_args().partial)))
