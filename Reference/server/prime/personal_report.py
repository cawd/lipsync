"""Offline aggregate view of personal_study.py metrics. Excludes text and frames."""
from collections import defaultdict
import json
import os
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from samples import atomic_writer

NAMES = {"stock": "Stock", "personal": "Personal", "mirror": "Mirror + mask",
         "early": "Early layers", "middle": "Middle layers", "mixed": "Both + masks",
         "wide": "Rank 32", "half": "Rank 16", "steady": "Rank 32 · slower",
         "double": "Rank 64", "wideview": "Rank 32 · mirror + mask"}


def quick_check(result):
    if result is None:
        return ""
    cohort = result["practice"]
    rows = []
    words = int(cohort["words"])
    for key, name in (("stock","Stock"),("research","Research"),("personal","Personal"),("candidate","Quick")):
        entry = cohort["models"][key]
        errors, exact = int(entry["errors"]), int(entry["exact"])
        if errors < 0 or not 0 <= exact <= 6 or words < 1:
            raise ValueError("Invalid quick score")
        rows.append(f'<section><div class="row"><b>{name}</b>'
                    f'<span>{errors} errors · {exact}/6 exact</span></div>'
                    f'<div class="track"><i style="width:{min(100,100*errors/words):.2f}%"></i></div></section>')
    return (f"<h2>Six new silent messages · {words} words</h2>"
            "<p>The Mac replayed the same six unseen clips with each reader, without cleanup. "
            "Shorter bars mean fewer word errors.</p>" + "".join(rows) +
            "<p>Quick learned from 18 original calibration clips and 10 new takes. "
            "This small check may reflect just one room and camera angle. Switch readers in LipSync → Model.</p>"
            "<h2>Earlier training trials</h2>")


def field_check(folder):
    if folder is None:
        return ""
    def load(name):
        return json.loads((folder / name).read_bytes())
    measurements = load("dual.json")
    cohorts = [("calibration", 6, 38), ("practice", 6, 41), ("later", 5, 40)]
    results = [
        ("Personal", measurements["original"]),
        ("Research", load("research.json")["cohorts"]),
        ("Quick", load("quick.json")["cohorts"]),
        ("Field", load("scores.json")["cohorts"]),
        ("Personal + Quick", measurements["withQuick"]),
        ("Personal + Research", measurements["withResearch"]),
    ]
    rows = []
    for name, scores in results:
        cells, total, exact = [], 0, 0
        for key, n, words in cohorts:
            group = scores[key]
            errors, hits = group["raw"]["errors"], group["raw"]["exact"]
            if ((group["clips"], group["words"]) != (n, words)
                    or type(errors) is not int or type(hits) is not int or errors < 0 or not 0 <= hits <= n):
                raise ValueError("Inconsistent personal comparison")
            cells.append(f"<td>{errors}</td>")
            total += errors
            exact += hits
        rows.append(f'<tr><th scope="row">{name}</th>' + "".join(cells)
                    + f'<td><b>{total}</b></td><td>{exact}/17</td></tr>')
    return ("""<h2>Mac replay · 17 clips</h2>
<p>Word errors before cleanup. Lower is better. Exact counts full phrases with zero errors.</p>
<div class="scroll"><table><thead><tr><th>Reader</th><th>Setup<br>/ 38</th><th>Practice<br>/ 41</th>
<th>Messages<br>/ 40</th><th>Total<br>/ 119</th><th>Exact</th></tr></thead><tbody>"""
            + "".join(rows) + """</tbody></table></div>
<p>Six calibration clips, six practice clips and five saved messages. These small, reused samples can favor the reader used to collect them. Personal is a frozen snapshot. Field adds earlier corrections to Quick’s training set. Field and the two combined readers are experiments only.</p>""")


def render(lines, done=False, quick=None, field=None):
    totals, history = {}, defaultdict(list)
    for line in lines:
        if not line.startswith("{") or not line.endswith("}"):
            continue
        row = json.loads(line)
        if "total" in row:
            totals[row["method"]] = row["total"]
        if "loss" in row:
            history[row["recipe"]].append(float(row["loss"]))
    refresh = "" if done else '<meta http-equiv="refresh" content="8">'
    page = f"""<!DOCTYPE html><html lang="en"><meta charset="utf-8">{refresh}
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>LipSync · Personal training</title>
<style>
:root{{color-scheme:light dark;font:15px/1.45 -apple-system,system-ui;font-variant-numeric:tabular-nums}}
body{{margin:5vh auto;padding:0 5%;max-width:740px}}header,.row{{display:flex;justify-content:space-between;align-items:center}}
h1{{letter-spacing:-.05em;font-size:34px;margin:30px 0 0}}h2{{font-size:17px;margin:30px 0 6px}}
small,p{{opacity:.68}}p{{margin:6px 0 20px}}section{{padding:14px 0;border-top:1px solid #8884}}
.track{{margin:9px 0 0;background:#8882;height:7px;border-radius:7px}}i{{display:block;background:currentColor;height:100%;border-radius:7px}}
.scroll{{overflow-x:auto}}table{{width:100%;border-collapse:collapse;font-size:14px}}
td,th{{padding:10px 6px;border-bottom:1px solid #8884;text-align:right;white-space:nowrap}}
th:first-child{{text-align:left;padding-left:0}}thead th{{font-weight:500;opacity:.7;font-size:12px}}
svg{{width:100%;height:66px}}summary{{cursor:pointer;font-size:13px;opacity:.8;margin-top:6px}}
</style><header><b>LipSync</b><small>Magical-Test · {"Complete" if done else "GPU study"}</small></header>
<h1>Personal training</h1>{field_check(field)}{quick_check(quick)}<p>Each of the 18 prompts takes a turn as a test clip. The other 12 prompts and 14 saved corrections train the model in each round.</p>
<h2>Word errors across 116 words</h2><p>Shorter bars are better. Exact counts show full sentences with no word errors. Scores use the GPU decoder.</p>"""
    for name, label in NAMES.items():
        row = totals.get(name)
        loss = history[name][:12]
        caption = f'{int(row["errors"])} errors · {int(row["exact"])}/18 exact' if row else (
            f'{len(loss)} of 12 passes' if loss else "Waiting")
        page += f'<section><div class="row"><b>{label}</b><span>{caption}</span></div>'
        if row:
            page += f'<div class="track"><i style="width:{min(100,100*int(row["errors"])/max(1,int(row["words"]))):.2f}%"></i></div>'
        if loss:
            page += '<details><summary>Training loss by round</summary><svg viewBox="0 0 312 60" preserveAspectRatio="none">'
            for i in range(0, len(loss), 4):
                group = loss[i:i+4]
                points = " ".join(f"{2+i*26+j*31},{56-49*x/max(.01,max(loss)):.1f}" for j,x in enumerate(group))
                page += f'<polyline points="{points}" fill="none" stroke="currentColor" stroke-width="2"/>'
            page += '</svg><small>' + ' · '.join(' → '.join(f'{v:.2f}' for v in loss[i:i+4]) for i in range(0,len(loss),4)) + '</small></details>'
        page += "</section>"
    return page + '<p>For model selection only. The six reserved prompts and later messages are checked separately on the Mac.</p></html>'


if __name__ == "__main__":
    os.umask(0o077)
    folder = Path(sys.argv[1])
    output = Path.home() / "Library/Application Support/LipSync/Learning/LipSync Personal.html"
    quick = json.loads(Path(sys.argv[2]).read_bytes()) if len(sys.argv) > 2 else None
    field = Path(sys.argv[3]) if len(sys.argv) > 3 else None
    for _ in range(150):
        done = (folder / "stopped").exists()
        lines = (folder / "progress.jsonl").read_text().splitlines()
        with atomic_writer(output) as stream:
            stream.write(render(lines, done, quick, field).encode())
        if done:
            break
        time.sleep(4)
