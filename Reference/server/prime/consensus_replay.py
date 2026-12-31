"""Study candidate agreement using only previously decoded public stock beams."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path

if __package__:
    from .repeat_replay import SOURCE, SELECTION, edits, verify, words
    from .speaker_split import partitions
else:
    from repeat_replay import SOURCE, SELECTION, edits, verify, words
    from speaker_split import partitions


def choose(paths, penalty):
    # A word of extra cost for leaving the default is a tie in favor of staying.
    if len(paths) != 3 or not all(paths):
        return 0
    ab, ac, bc = edits(paths[0],paths[1]), edits(paths[0],paths[2]), edits(paths[1],paths[2])
    risk = [ab+ac,ab+bc+penalty,ac+bc+penalty]
    return risk.index(min(risk))


def score(rows, packets, penalty):
    stats = Counter()
    for r in rows:
        pred = packets[r["id"]]
        if pred["hash"] != r["sha256"]:
            raise ValueError("Unexpected prediction")
        paths = pred["base"]["beams"] or [""]
        index = choose(paths,penalty)
        costs = [edits(r["reference"],s) for s in paths]
        if costs[0] != pred['base']['errors'] or min(costs) != pred['base']['best3']:
            raise ValueError("Public scores did not reproduce")
        a,b = costs[0], costs[index]
        stats.update(clips=1,words=len(words(r["reference"])),errors=a,exact=int(a==0),
                     trial=b,trial_exact=int(b==0),changed=int(index!=0),better=int(b<a),
                     worse=int(b>a),oracle=min(costs),oracle_exact=int(min(costs)==0))
    return stats


def evaluate(source):
    verify(SOURCE/"selection.json",SELECTION)
    labels = json.loads((source/"manifest.json").read_bytes())
    inventory = {r["id"]:r for r in json.loads((SOURCE/"selection.json").read_bytes())["inputs"]
                 if r["group"]=="tal"}
    if len(labels)!=1503 or len(inventory)!=1503:
        raise ValueError("Incomplete manifest")
    for r in labels:
        item = inventory[r["id"]]
        if hashlib.sha256(r['reference'].encode()).hexdigest()!=item['label']:
            raise ValueError("Unknown label")
        r["sha256"] = item["sha256"]
    splits = partitions(labels)
    packets = {r["id"]:r for path in (SOURCE/"scores").glob("*.json")
               for r in json.loads(path.read_bytes()) if r["group"]=="tal"}
    dev = {p:score(splits["dev"],packets,p) for p in [0,1,2]}
    eligible = [p for p,r in dev.items() if r['trial'] < r['errors'] and r['trial_exact']>=r['exact']]
    winner = min(eligible,key=lambda p:(dev[p]['trial'],-dev[p]['trial_exact'],-p),default=None)
    return dict(dev=dev,selected=winner,
                test=None if winner is None else score(splits['test'],packets,winner))


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('source',type=Path)
    print(json.dumps(evaluate(cli.parse_args().source)))
