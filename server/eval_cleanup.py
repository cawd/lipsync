"""Secondary, read-only comparison of frozen CPU cleanup policies on the paired run.

Set PYTHONPATH to the lib folder prepared by scripts/cleanup-study.sh. Never
mix this trial's outputs into the installed reader's first-pass scores.
"""
import argparse
from collections import Counter, defaultdict
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import runpy
import time

from eval5k import WORK, TARGET
from progress import save, ROOT
from train import word_errors


def trial(rows, values, targets):
    result = Counter(clips=len(rows), wins=0, losses=0, swaps=0)
    for (key, current, _), gains in zip(rows, values, strict=True):
        alternative = max(gains, key=gains.get, default=None)
        chosen = alternative if alternative and gains[alternative] > 8 else current
        expected = targets[key]
        before = word_errors(expected, current)
        after = word_errors(expected, chosen)
        result.update(dict(before=before, after=after, swaps=int(chosen!=current),
                           wins=int(before>after), losses=int(before<after),
                           exact=int(after==0), previousExact=int(before==0)))
    return result


def collect(source, cache, follow):
    import torch
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    code = runpy.run_path(str(Path(__file__).resolve().parents[1]/"scripts/cleanup-study.py"))
    guard = code['Guard']()
    code['self_check'](guard)
    scorers = {k:code[name](cache) for k,name in [('smol','Scorer'),('masked','MaskedScorer')]}
    labels = {}
    dest = WORK / "rescored"
    dest.mkdir(mode=0o700, exist_ok=True)
    while True:
        grouped = defaultdict(lambda: defaultdict(Counter))
        count = 0
        for scorefile in sorted((WORK/"scores").glob("*.json")):
            output = dest / scorefile.name
            if not output.exists():
                items = json.loads(scorefile.read_text())
                key = items[0]["group"]
                assert all(row["group"]==key for row in items)
                if key not in labels:
                    labels[key] = {i["id"]:i["reference"] for i in json.loads(
                        (source/key/"manifest.json").read_text())}
                rows = [(row["id"],row["personal"]["clean"],row["personal"]["beams"]) for row in items]
                stats={}
                for name, scorer in scorers.items():
                    with redirect_stdout(io.StringIO()):
                        gains = code["scores"](rows,scorer,guard)
                    stats[name] = trial(rows,gains,labels[key])
                save(output,json.dumps(dict(group=key,measurements=stats)))
            data = json.loads(output.read_bytes())
            count += data['measurements']['smol']['clips']
            for kind, values in data["measurements"].items():
                grouped[data['group']][kind].update(values)
        save(WORK/'cleanup-results.json', json.dumps(dict(scored=count,results=grouped)))
        if count >= TARGET or not follow:
            break
        status = json.loads((ROOT/'eval5k.json').read_bytes())
        if status['state'] in ('failed','paused'):
            break
        time.sleep(20)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=WORK/'inputs')
    parser.add_argument('--cache', type=Path, required=True)
    parser.add_argument('--follow', action='store_true')
    args=parser.parse_args()
    os.umask(0o077)
    collect(args.source,args.cache,args.follow)
