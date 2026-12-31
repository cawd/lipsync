"""Offline fusion of public beam lists, separate from the frozen two-reader scores.

Use the first 100 paired WildVSR recordings for parameter selection, then lock a
policy. Never use phrase prompts, test-set vocabulary, or speaker ID to predict.
"""
import argparse
from collections import defaultdict
from functools import lru_cache
import json
from pathlib import Path
import re

from cleanup import words
from eval5k import WORK, restore
from progress import save
from train import word_errors


def protected(text):
    # Require agreement on names directly after an introduction, dates, polarity,
    # amounts and numbers. If the readings disagree, keep the current reading.
    lower = text.lower().replace("’", "'")
    name = re.search(r"\b(?:my name is|call me|named|i am|i'm|this is)\b.*", lower)
    return (name.group() if name else "", tuple(re.findall(
        r"\d+|\b(?:no|not|none|never|cannot|without|only|yes|before|after|left|right|"
        r"\w+n't|zero|one|two|three|four|five|six|seven|eight|nine|ten|"
        r"\w+teen|\w+ty|thousand|hundred|million|\w+day|tomorrow)\b", lower)))


def candidates(item):
    a, b = item['personal'], item['base']
    prior = a["clean"]
    if not a["beams"] or not b["beams"] or prior != a["beams"][0]:
        return [prior], [(0, 0)]
    rows = [a["beams"], b["beams"]]
    choices = list(dict.fromkeys([prior]+[s for lines in rows for s in lines
                        if len(words(s)) >= 3 and protected(s) == protected(prior)]))

    @lru_cache(maxsize=36)
    def distance(x, y):
        return word_errors(x, y)
    def risk(candidate, lines):
        weights = [4, 2, 1][:len(lines)]
        return sum(weight * distance(candidate, beam) for weight, beam in zip(weights, lines)) / sum(weights)
    return choices, [(risk(s, rows[0]), risk(s, rows[1])) for s in choices]


def choose(data, weight, penalty):
    options, risks = data
    def cost(i):
        a, b = risks[i]
        return (1-weight)*a + weight*b + (penalty if i else 0.)
    return options[min(range(len(options)), key=cost)]


def assess(rows, labels, policies):
    stats = {p: defaultdict(int) for p in policies}
    for item in rows:
        inputs = candidates(item)
        for params in policies:
            text = choose(inputs, *params)
            # Only the scorer sees the reference.
            expected = labels[(item['group'], item['id'])]
            errors = word_errors(expected, text)
            delta = errors - item["personal"]["cleanErrors"]
            row = stats[params]
            row["clips"] += 1
            row["words"] += item["words"]
            row["base"] += item["base"]["cleanErrors"]
            row["personal"] += item["personal"]["cleanErrors"]
            row["combined"] += errors
            row["improved"] += delta < 0
            row["hurt"] += delta > 0
            row["exact"] += errors == 0
    return stats


def run(source):
    rows = restore()
    if len(rows)<100 or any(r['group']!='wild' for r in rows[:100]):
        raise ValueError('Require the original 100 development recordings.')
    labels = {}
    for key in {r["group"] for r in rows}:
        for row in json.loads((source/key/'manifest.json').read_text()):
            labels[key, row['id']] = row["reference"]
    lock = WORK/'ensemble-policy.json'
    if not lock.exists():
        policies = [(w,p) for w in (0.,.25,.5,.75,1.) for p in (0.,.25,.5,1.)]
        scores = assess(rows[:100], labels, policies)
        winner = min(policies, key=lambda k:(scores[k]['combined'],scores[k]['hurt'],-k[1],k[0]))
        save(lock, json.dumps(dict(policy=winner,development=scores[winner],
                                   samples=[r['hash'] for r in rows[:100]])))
    recipe = json.loads(lock.read_text())
    if recipe["samples"] != [r["hash"] for r in rows[:100]]:
        raise ValueError('Development set changed')
    policy = tuple(recipe["policy"])
    held = defaultdict(list)
    earlier = {r["id"] for r in json.loads((source/'wild/provenance.json').read_text())["included"]
               if r.get("previous")}
    for r in rows[100:]:
        if r['group']=='wild' and r['id'] in earlier:
            continue
        if r['group']=='tal' and r['id'].startswith(('TaL80_01fi_', 'TaL80_03mn_')):
            continue
        held[r["group"]].append(r)
    report = dict(policy=policy,development=recipe['development'],
                  unseen={k:assess(group,labels,[policy])[policy] for k,group in held.items()})
    save(WORK/'ensemble-results.json',json.dumps(report))
    print(json.dumps(report))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=Path('/tmp/ls5k'))
    run(parser.parse_args().source)
