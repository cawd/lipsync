"""Aggregate-only, CPU replay of three fixed public readers. No model or test-panel loader.

python -B prime/consensus_study.py --public-data-only --study dev
python -B prime/consensus_study.py --public-data-only --study transfer
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
import random
import re


READERS = ("stock", "base", "balanced")
TRANSFER = ("reserve", "later", "days")
CONFIRM = "frontier/clean-confirm/"
CONTINUED = "frontier/conversation-mix/continued/"
# Immutable outputs and paired reports from clean_panel.py and clean_transfer.py.
# No directory traversal, globbing or fallback to the older stock job.
PINS = {
    CONFIRM + "base-dev.json": "2739e1b9702c6303405b8d7a264673ffbcc2355011c9a4df3914af02d2d03607",
    CONFIRM + "weighted-dev.json": "d126e922a05d4dd513c5ccc9d01115448aa0759f433d06cea356317bfbfce0b5",
    CONFIRM + "base-dev-scores.json": "5e1de165a5133d38e82cacfff01c4a4e9da7c85347f042061e8bb20e191322b0",
    CONFIRM + "weighted-dev-scores.json": "3adb4ed7502121c86c80493d11ce338ed0aaf042507625c8a57d1c7e5ba10b06",
    CONFIRM + "stock-current.json": "a4e722b7ebb018463334405c781b02418ff334010cefd0377a9ec55c6312434d",
    CONFIRM + "base-depth.json": "a15d3775da19f91d22599f80280b2959b405f6d878816ab58a5e0cd99b336c81",
    CONFIRM + "weighted-depth.json": "25338f21f52032feddd8546360fd06e1bf29aa3d2e7c3e38ae7748b85cb2f729",
    CONFIRM + "base-depth-scores.json": "668a7837c8297b3fecc8d506b5a48493bad3d6e77c683819f81077e6f4e41d63",
    CONFIRM + "weighted-depth-scores.json": "7d171530bad9bf117a0c87870a3c6946ddc005f72d958604fdb2f297dd02c82f",
    "clean-prior/panel-dev/index.json": "a7e7337af4003efd2815e050d85fcaa081c686242e8c425ba080eb77da975057",
    "clean-prior/sealed/dev.json": "2967db0ee5baacce46e8dea58d0f11de16fe98bdabe30c80af6452247cf6825e",
    "reserve/index.json": "f1aca49c40d5c6cbd3fba7a6cfabd2661bc41aabea685c12beb99a5dcf50c70a",
    "reserve/sealed/manifest.json": "7da57e20fb2f9bd180fbcf6147b883218637e4150d9025133624ad96cc71f636",
    CONTINUED + "inventory.json": "4c8f71d1921c44a09d3e2b1e3ac8026621b3875eb038c5402689ff9f9d3ff571",
    CONTINUED + "manifest.json": "93214e488c7fc19fc039c0f0d32fd55c25cebe656b8e0c79fcc3494ef301a868",
    "tal-sessions/index.json": "9ad6ccccc9857be971cc476a85320a41cb8843c940a49e93ab77689e6ee25c16",
    "tal-sessions/sealed/manifest.json": "de8d8e98fed700d7358c658c660fa863584c9ec7d92e866de933a5373972df89",
}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def checked(root, name):
    require(name in PINS, "Unknown public packet")
    path = root
    for part in Path(name).parts:
        path = path / part
        require(not path.is_symlink(), "Linked packet")
    raw = path.read_bytes()
    require(sha256(raw).hexdigest() == PINS[name], "Changed public packet")
    return json.loads(raw)


def words(text):
    # Same normalization as evaluate.words, without importing the model.
    return tuple(re.findall(r"\w+", text.casefold()))


def table(a, b):
    rows = [list(range(len(b) + 1))]
    for i, left in enumerate(a, 1):
        prev, row = rows[-1], [i]
        for j, right in enumerate(b):
            row.append(min(prev[j] + (left != right), prev[j+1] + 1, row[-1] + 1))
        rows.append(row)
    return rows


def align(anchor, path):
    """Even slots hold whole insertions. Odd slots hold one aligned word or a gap."""
    cost = table(anchor, path)
    i, j = len(anchor), len(path)
    slots = [()] * (2*i + 1)
    while i or j:
        if i and j and cost[i][j] == cost[i-1][j-1] + (anchor[i-1] != path[j-1]):
            slots[2*i-1] = (path[j-1],)
            i, j = i-1, j-1
        elif i and cost[i][j] == cost[i-1][j] + 1:
            i -= 1
        else:
            slots[2*i] = (path[j-1],) + slots[2*i]
            j -= 1
    return slots


def weights(lists, depth):
    # 21 units per reader, allowing exact 4:2:1 or 4:2 normalization.
    scales = {1: (21,), 2: (14, 7), 3: (12, 6, 3)}
    votes = Counter()
    for rank in range(depth):
        for paths in lists:
            if rank < len(paths):
                votes[paths[rank]] += scales[min(depth, len(paths))][rank]
    return votes


def vote(anchor, votes):
    aligned = [align(anchor, path) for path in votes]
    result = []
    for default, column in zip(align(anchor, anchor), zip(*aligned, strict=True), strict=True):
        counts = Counter()
        for chunk, weight in zip(column, votes.values(), strict=True):
            counts[chunk] += weight
        best, weight = counts.most_common(1)[0]
        result.extend(best if 2 * weight > votes.total() else default)
    return tuple(result)


def propose(raw):
    """Only predictions enter this step. Each row is stock, base, balanced."""
    require(len(raw) == 3 and all(isinstance(paths, list) and 1 <= len(paths) <= 3
            and all(isinstance(p, str) for p in paths) for paths in raw), "Invalid n-best list")
    lists = [tuple(dict.fromkeys(map(words, paths))) for paths in raw]
    choices = {name: paths[0] for name, paths in zip(READERS, lists, strict=True)}
    anchor = choices["stock"]
    distances = {}

    def distance(a, b):
        key = (a, b) if a < b else (b, a)
        if key not in distances:
            distances[key] = 0 if a == b else table(a, b)[-1][-1]
        return distances[key]

    def medoid(votes):
        # Counter iteration preserves first occurrence by rank, then reader.
        return min(votes, key=lambda a: sum(w*distance(a, b) for b, w in votes.items()))

    # Match consensus_replay.choose with zero penalty and its empty-list guard.
    complete = len(raw[0]) == 3 and all(raw[0])
    choices["stock_medoid"] = medoid(Counter(map(words, raw[0]))) if complete else anchor
    for depth in (1, 3):
        votes = weights(lists, depth)
        choices[f"vote{depth}"] = vote(anchor, votes)
        choices[f"medoid{depth}"] = medoid(votes)
    return lists, choices


def measure(proposal, reference, cluster):
    lists, choices = proposal
    ref = words(reference)
    require(ref, "Empty reference")
    pool = set().union(*lists)
    costs = {p: table(ref, p)[-1][-1] for p in pool.union(choices.values())}
    errors = {name: costs[path] for name, path in choices.items()}
    errors["pool1"] = min(errors[name] for name in READERS)
    errors["pool3"] = min(costs[p] for p in pool)
    for name, paths in zip(READERS, lists, strict=True):
        errors[name + "3"] = min(costs[p] for p in paths)
    distinct = {name + "3": len(paths) for name, paths in zip(READERS, lists, strict=True)}
    distinct.update(pool1=len({paths[0] for paths in lists}), pool3=len(pool))
    return dict(cluster=cluster, words=len(ref), errors=errors, distinct=distinct,
                changed={name for name, p in choices.items() if p != choices["stock"]},
                novel={name for name, p in choices.items() if p not in pool})


def paired(rows, before, after):
    pairs = [(r["errors"][before], r["errors"][after]) for r in rows]
    return dict(improved=sum(b < a for a, b in pairs), hurt=sum(b > a for a, b in pairs),
                gain=sum(b == 0 < a for a, b in pairs), loss=sum(a == 0 < b for a, b in pairs))


def interval(rows, before, after):
    """As in paired_report.compare. Resample speakers on dev and sessions on transfer."""
    blocks = {}
    for row in rows:
        block = blocks.setdefault(row["cluster"], [0, 0])
        block[0] += row["words"]
        block[1] += row["errors"][after] - row["errors"][before]
    units = [blocks[key] for key in sorted(blocks)]
    require(len(units) >= 2, "Insufficient clusters")
    rng = random.Random(42)
    samples = []
    for _ in range(10_000):
        sample = rng.choices(units, k=len(units))
        samples.append(100 * sum(d for _, d in sample) / sum(n for n, _ in sample))
    samples.sort()

    def percentile(q):
        pos = q * (len(samples) - 1)
        i = int(pos)
        return round(samples[i] + (samples[i+1] - samples[i]) * (pos-i), 4)

    return dict(delta_pp=round(100*sum(d for _, d in units)/sum(n for n, _ in units), 4),
                ci95_pp=[percentile(.025), percentile(.975)],
                clusters_improved=sum(d < 0 for _, d in units),
                clusters_hurt=sum(d > 0 for _, d in units))


def summarize(rows, *, full=False):
    require(rows, "Empty cohort")
    n = sum(r["words"] for r in rows)
    scores = {}
    for name in rows[0]["errors"]:
        costs = [r["errors"][name] for r in rows]
        scores[name] = dict(errors=sum(costs), exact=costs.count(0), wer=sum(costs)/n)
    vs_stock = {}
    for name in scores:
        if name in ("pool1", "pool3", "stock3", "base3", "balanced3"):
            continue
        comparison = paired(rows, "stock", name)
        changed = sum(name in r["changed"] for r in rows)
        novel = [r for r in rows if name in r["novel"]]
        vs_stock[name] = dict(**comparison, changed=changed,
            tied_changed=changed-comparison["improved"]-comparison["hurt"], novel=len(novel),
            novel_vs_stock=paired(novel, "stock", name), novel_vs_pool=paired(novel, "pool3", name))
    primary = {}
    for reader in READERS:
        primary[reader] = paired(rows, reader, "vote1")
        if full:
            primary[reader].update(interval(rows, reader, "vote1"))
    complements = {}
    for depth, suffix in ((1, ""), (3, "3")):
        pool = f"pool{depth}"
        for reader in READERS:
            key = reader + suffix
            other = [r + suffix for r in READERS if r != reader]
            exclusive = [r["errors"] for r in rows
                         if r["errors"][key] < min(r["errors"][k] for k in other)]
            complements[key] = dict(**paired(rows, key, pool),
                                    saved=scores[key]["errors"]-scores[pool]["errors"],
                                    unique_best=len(exclusive),
                                    unique_exact=sum(err[key] == 0 for err in exclusive))
    return dict(clips=len(rows), words=n, clusters=len({r["cluster"] for r in rows}),
                scores=scores, vs_stock=vs_stock, vote1_vs=primary, pooling=complements,
                mean_choices={key: sum(r["distinct"][key] for r in rows)/len(rows)
                              for key in rows[0]["distinct"]},
                pool1_vs_top3={k: paired(rows, k + "3", "pool1") for k in READERS},
                pool3_vs_pool1=paired(rows, "pool1", "pool3"),
                meets_rule=all(scores["vote1"]["errors"] < scores[name]["errors"] and
                               scores["vote1"]["exact"] >= scores[name]["exact"] for name in READERS))


def freeze(rows, arms, block):
    ids = [r["id"] for r in rows]
    require(len(ids) == len(set(ids)) and all("reference" not in r for r in rows),
            "Repeated or labeled query")
    require(len(arms) == len(READERS) and all(len(a) == len(rows) for a in arms),
            "Unmatched reader lists")
    proposals = [propose(raw) for raw in zip(*arms, strict=True)]
    return ids, [r[block] for r in rows], proposals


def development(root):
    panel = checked(root, "clean-prior/panel-dev/index.json")
    rows = [r for r in panel if r["role"] == "check"]
    outputs = []
    for stem in ("base-dev", "weighted-dev"):
        packet = checked(root, CONFIRM + stem + ".json")
        p = packet["protocol"]
        require((p["split"], p["shots"], p["passes"], p["seed"], p["beam"]) == ("dev", 4, 4, 42, 6),
                "Wrong development protocol")
        for backbone in ("stock", "clean"):
            predictions = packet["predictions"][backbone]
            require([r["id"] for r in predictions] == [r["id"] for r in rows],
                    "Unmatched development order")
            outputs.append([r["attention"] for r in predictions])
    require(outputs[0] == outputs[2], "Development stock lists disagree")
    return {"dev": freeze(rows, [outputs[0], outputs[1], outputs[3]], "user")}


def transfer(root):
    packets = [checked(root, CONFIRM + stem + ".json")
               for stem in ("stock-current", "base-depth", "weighted-depth")]
    recipe = packets[0]["design"]["recipe"]
    require(all(d["design"]["recipe"] == recipe and d["design"]["groups"] == list(TRANSFER)
                for d in packets) and
            (recipe["support"], recipe["passes"], recipe["seed"], recipe["beam"]) == (24, 4, 42, 6),
            "Unmatched transfer protocol")
    # Same unlabeled 300-clip slice as lowshot_advance.extra_rows.
    inventory = checked(root, CONTINUED + "inventory.json")
    accepted = [r for s in inventory for r in s["rows"] if "excluded" not in r]
    later = [dict(id=r["id"], session=int(r["id"].split("_")[1])//50+1) for r in accepted[324:624]]
    groups = dict(reserve=checked(root, "reserve/index.json")[24:], later=later,
                  days=checked(root, "tal-sessions/index.json")[24:])
    return {name: freeze(rows, [d[name]["attention"] for d in packets], "session")
            for name, rows in groups.items()}


def references(root, group, ids):
    if group == "dev":
        panel = checked(root, "clean-prior/panel-dev/index.json")
        labels = checked(root, "clean-prior/sealed/dev.json")
        labels = [key for r, key in zip(panel, labels, strict=True) if r["role"] == "check"]
    elif group == "reserve":
        labels = checked(root, "reserve/sealed/manifest.json")
    elif group == "later":
        labels = checked(root, CONTINUED + "manifest.json")[-300:]
    elif group == "days":
        labels = checked(root, "tal-sessions/sealed/manifest.json")[24:]
    else:
        raise ValueError("Unknown cohort")
    require([r["id"] for r in labels] == ids, "Wrong reference order")
    return [r["reference"] for r in labels]


def verify(result, name, original):
    first, best = result["scores"][name], result["scores"][name + "3"]
    reproduced = dict(clips=result["clips"], words=result["words"],
                      errors=first["errors"], exact=first["exact"],
                      best3=best["errors"], exact_best3=best["exact"])
    require(all(original[k] == v for k, v in reproduced.items()), "Public scores did not reproduce")


def verify_reports(root, results):
    dev = "dev" in results
    for stem, reader in (("base", "base"), ("weighted", "balanced")):
        path = CONFIRM + stem + ("-dev" if dev else "-depth")
        report = checked(root, path + "-scores.json")
        require(report["predictions_sha256" if dev else "source"] == PINS[path + ".json"],
                "Unmatched score packet")
        if not dev:
            require(report["matched_stock"]["sha256"] == PINS[CONFIRM + "stock-current.json"],
                    "Wrong stock baseline")
        for group, summaries in results.items():
            for subset, result in summaries.items():
                if dev:
                    stock = report[subset]["stock"]["scores"]["attention"]
                    clean = report[subset]["clean"]["scores"]["attention"]
                else:
                    arm = (report["days"][subset] if group == "days" else
                           report[group + ("_short" if subset == "short" else "")])
                    stock, clean = arm["scores"]["stock"], arm["scores"]["attention"]
                verify(result, "stock", stock)
                verify(result, reader, clean)


def replay(root, study):
    require(study in ("dev", "transfer"), "Unknown study")
    frozen = development(root) if study == "dev" else transfer(root)
    results = {}
    for group, (ids, clusters, proposals) in frozen.items():
        refs = references(root, group, ids)
        rows = [measure(p, ref, c) for p, ref, c in zip(proposals, refs, clusters, strict=True)]
        results[group] = dict(all=summarize(rows, full=True),
                              short=summarize([r for r in rows if 5 <= r["words"] <= 8]))
    verify_reports(root, results)
    return results


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--public-root", type=Path, default=Path("/tmp/ls5k"))
    cli.add_argument("--study", choices=("dev", "transfer"), required=True)
    args = cli.parse_args()
    print(json.dumps(replay(args.public_root, args.study), sort_keys=True))
