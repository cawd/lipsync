"""Replay a small contextual selector on already scored public n-best lists.

Run from server/ with python -B prime/context_probe.py --public-data-only --study dev
and then --study transfer. No model downloads, network access, audio or video.
"""
import argparse
from collections import Counter, defaultdict
from hashlib import sha256
import json
import math
from pathlib import Path
import random
from statistics import median
from time import perf_counter_ns

if __package__:
    from . import consensus_study as public
else:
    import consensus_study as public


PLAN = "2ab269d3865a677117ea1862f0b9a03e00f80138fcfc779e2e2c2e0f35f38b8e"
SESSIONS = "689730d6c7a0689d130be7153e026dd15a99428fe06197565b388dacba66bda6"
PROTECTED = set("""
no not never none neither nor nobody nothing nowhere without cannot cant dont wont
isn aren wasn weren don doesn didn hasn haven hadn wouldn couldn shouldn won mustn
would could should must can might will s d ll m re ve t
i me my mine myself we us our ours ourselves you your yours yourself yourselves
he him his himself she her hers herself it its itself they them their theirs themselves
zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen
fifteen sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy
eighty ninety hundred thousand million billion trillion half quarter minus negative
percent first second third few more less all any every each both some
""".split())
MIN_RATIO = math.log(4)
MIN_LIFT = math.log(2)
require = public.require


def pinned(path, pin):
    require(not path.is_symlink() and not path.parent.is_symlink() and path.is_file(),
            "Unknown training packet")
    raw = path.read_bytes()
    require(sha256(raw).hexdigest() == pin, "Unverified training packet")
    return json.loads(raw)


def allowed(plan, inventory, enrollment):
    """Reject entire recordings before reading any of their transcript files."""
    excluded = {s["session"] for s in inventory}
    require(all(r["role"] == "fit" and r["id"].startswith("train_") for r in enrollment),
            "Expected training support only")
    excluded.update(r["session"] for r in enrollment)
    excluded.add(1446 // 50 + 1)  # train_01446, previously audited release duplicate
    return {s["session"]: s["json_sha256"] for s in plan["sessions"]
            if s["session"] not in excluded}


def training(root):
    plan = pinned(root / "conversation/plan.json", PLAN)
    inventory = public.checked(root, public.CONTINUED + "inventory.json")
    enrollment = public.checked(root, "reserve/index.json")[:24]
    sessions = allowed(plan, inventory, enrollment)
    digest = sha256(" ".join(map(str, sorted(sessions))).encode()).hexdigest()
    require(len(sessions) == 61 and digest == SESSIONS, "Wrong training recordings")
    corpus = []
    for session, pin in sorted(sessions.items()):
        rows = pinned(root / f"reserve/silent_train_{session:03}.json", pin)
        keys = [f"train_{(session-1)*50+i:05}" for i in range(50)]
        require(list(rows) == keys, "Wrong training session")
        for item in rows.values():
            tokens = public.words(item["transcript"])
            require(tokens, "Empty training text")
            corpus.append((session, tokens))
    return corpus


def normalized(tokens):
    # The conversation planner also collapses spaces to catch tokenization variants.
    return "".join(tokens).replace("_", "")


def audit(seen, references):
    require(not any(normalized(public.words(ref)) in seen for ref in references),
            "Training prompt repeated in scoring set")


def neighbor(tokens, i):
    return tokens[i] if 0 <= i < len(tokens) else "<boundary>"


def local_span(first, candidate):
    if len(first) != len(candidate):
        return ()
    changed = tuple(i for i, (a, b) in enumerate(zip(first, candidate)) if a != b)
    return changed if changed and changed[-1] - changed[0] <= 1 else ()


def single_gap(a, b):
    """Oracle diagnostic only. A lone insertion or deletion with all other words fixed."""
    if abs(len(a) - len(b)) != 1:
        return False
    short, long = sorted((a, b), key=len)
    i = next((i for i, word in enumerate(short) if long[i] != word), len(short))
    return short[i:] == long[i+1:]


class Context:
    """Two directional trigrams with a shared training-only unigram distribution."""

    def __init__(self, corpus, *, shuffle=False):
        rng = random.Random(42)
        self.counts = Counter()
        recordings = defaultdict(set)
        events = defaultdict(Counter)
        for session, words in corpus:
            tokens = list(words)
            if shuffle:
                rng.shuffle(tokens)
            self.counts.update(tokens)
            for i, token in enumerate(tokens):
                recordings[token].add(session)
                for step in (-1, 1):
                    near, far = neighbor(tokens, i+step), neighbor(tokens, i+2*step)
                    events[step, near][token] += 1
                    events[step, near, far][token] += 1
        self.total = self.counts.total()
        require(self.total > 0, "Missing training words")
        self.allowed = {word for word, sessions in recordings.items()
                        if len(sessions) >= 3 and word not in PROTECTED and word.isalpha()}
        self.events = {h: (counts, len(counts), counts.total()) for h, counts in events.items()}

    def probability(self, tokens, i, step):
        token = tokens[i]
        p = self.counts[token] / self.total
        near, far = neighbor(tokens, i+step), neighbor(tokens, i+2*step)
        for history in ((step, near), (step, near, far)):
            record = self.events.get(history)
            if record:
                counts, types, total = record
                p = (counts[token] + types*p) / (total+types)
        return p

    def span(self, first, candidate):
        changed = local_span(first, candidate)
        if any(first[i] not in self.allowed or candidate[i] not in self.allowed for i in changed):
            return ()
        return changed

    def choose(self, paths, *, unigram=False):
        require(1 <= len(paths) <= 3, "Expected one to three candidates")
        first, best, winner = paths[0], -math.inf, 0
        for rank, candidate in enumerate(paths[1:], 1):
            span = self.span(first, candidate)
            if not span:
                continue
            prior = sum(math.log(self.counts[candidate[i]] / self.counts[first[i]])
                        for i in span) / len(span)
            score = prior
            if not unigram:
                ratios = [sum(math.log(self.probability(candidate, i, step) /
                                       self.probability(first, i, step)) for i in span) / len(span)
                          for step in (-1, 1)]
                score = sum(ratios) / 2
                if min(ratios) <= 0 or score - prior < MIN_LIFT:
                    continue
            if score >= MIN_RATIO and score > best:
                winner, best = rank, score
        return winner


def decide(paths, model, shuffled, timings=None):
    """References are unavailable when choosing a candidate."""
    start = perf_counter_ns() if timings is not None else 0
    context = model.choose(paths)
    if timings is not None:
        timings.append(perf_counter_ns() - start)
    eligible = [0] + [i for i, p in enumerate(paths[1:], 1) if model.span(paths[0], p)]
    ranks = dict(context=context, frequency=model.choose(paths, unigram=True),
                 shuffled=shuffled.choose(paths))
    require(all(i in eligible for i in ranks.values()), "Mismatched control eligibility")
    return paths, ranks, eligible


def measure(decision, ref, cluster):
    paths, ranks, eligible = decision
    costs = [public.table(ref, p)[-1][-1] for p in paths]
    errors = {name: costs[i] for name, i in ranks.items()}
    errors.update(first=costs[0], best3=min(costs), eligible=min(costs[i] for i in eligible))
    # Post-hoc oracle breakdown only. No selector sees any of these costs.
    same_length, local, gaps = [0], [0], []
    for index, path in enumerate(paths[1:], 1):
        if len(path) == len(paths[0]):
            same_length.append(index)
            if local_span(paths[0], path):
                local.append(index)
        elif single_gap(paths[0], path):
            gaps.append(index)
    errors.update(same_length=min(costs[i] for i in same_length), local=min(costs[i] for i in local),
                  same_or_gap=min(costs[i] for i in same_length + gaps))
    return dict(words=len(ref), cluster=cluster, errors=errors, ranks=ranks, eligible=len(eligible)>1)


def aggregate(rows):
    require(rows, "Missing scored clips")
    total = sum(r["words"] for r in rows)
    scores = {}
    for name in rows[0]["errors"]:
        errors = [r["errors"][name] for r in rows]
        scores[name] = dict(errors=sum(errors), exact=errors.count(0), wer=sum(errors)/total)
    comparison = {}
    for name in ("context", "frequency", "shuffled"):
        diff = public.paired(rows, "first", name)
        changes = sum(r["ranks"][name] > 0 for r in rows)
        comparison[name] = dict(**diff, changed=changes,
                                tied_changed=changes-diff["improved"]-diff["hurt"])
    if len({r["cluster"] for r in rows}) > 1:
        comparison["context"].update(public.interval(rows, "first", "context"))
    return dict(scores=scores, comparisons=comparison,
                eligible_clips=sum(r["eligible"] for r in rows),
                eligible_improvable=sum(r["errors"]["eligible"] < r["errors"]["first"] for r in rows))


def summarize(rows, indices):
    indices = tuple(indices)
    readers, scores = {}, {}
    for name, values in rows.items():
        readers[name] = aggregate([values[i] for i in indices])
        scores[name] = readers[name]["scores"]["first"]
        scores[name+"3"] = readers[name]["scores"]["best3"]
    return dict(clips=len(indices), words=sum(rows["stock"][i]["words"] for i in indices),
                readers=readers, scores=scores)


def passes(group, scores):
    if group == "days":
        return (scores["context"]["errors"] <= scores["first"]["errors"] and
                scores["context"]["exact"] >= scores["first"]["exact"])
    return all(scores["context"]["errors"] < scores[key]["errors"] and
               scores["context"]["exact"] >= scores[key]["exact"]
               for key in ("first", "frequency", "shuffled"))


def run(root, study, *, timing=False):
    require(study in ("dev", "transfer"), "Unexpected public study")
    corpus = training(root)
    seen = {normalized(words) for _, words in corpus}
    require(len(seen) == len(corpus) == 3050, "Repeated or missing training text")
    model, shuffled = Context(corpus), Context(corpus, shuffle=True)
    require(model.counts == shuffled.counts and model.allowed == shuffled.allowed,
            "Word-order control changed vocabulary")
    packets = public.development(root) if study == "dev" else public.transfer(root)
    timings = [] if timing else None
    decisions = {}
    for group, (ids, clusters, proposals) in packets.items():
        # Use only normalized individual lists. Ignore all cross-reader selections.
        decisions[group] = {reader: [decide(lists[i], model, shuffled, timings if i == 0 else None)
                                     for lists, _ in proposals]
                            for i, reader in enumerate(public.READERS)}

    results = {}
    for group, (ids, clusters, _) in packets.items():
        refs = public.references(root, group, ids)
        audit(seen, refs)
        targets = list(map(public.words, refs))
        rows = {name: [measure(d, t, c) for d, t, c in zip(items, targets, clusters, strict=True)]
                for name, items in decisions[group].items()}
        short = [i for i, ref in enumerate(targets) if 5 <= len(ref) <= 8]
        results[group] = dict(all=summarize(rows, range(len(targets))), short=summarize(rows, short))
    public.verify_reports(root, results)
    for summaries in results.values():
        for summary in summaries.values():
            del summary["scores"]  # Remove the duplicated verification fields.
    report = dict(training=dict(sessions=len({n for n, _ in corpus}), clips=len(corpus),
                                words=model.total, vocabulary=len(model.counts),
                                eligible_types=len(model.allowed), contexts=len(model.events)),
                  exact_training_overlaps=0, results=results)
    if study == "transfer":
        report["met_rule"] = all(passes(group, results[group]["short"]["readers"]["stock"]["scores"])
                                 for group in public.TRANSFER)
    if timings:
        report["stock_selector_us"] = dict(clips=len(timings), median=median(timings)/1000,
                                           p95=sorted(timings)[math.ceil(.95*len(timings))-1]/1000)
    return report


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--public-root", type=Path, default=Path("/tmp/ls5k"))
    cli.add_argument("--study", choices=("dev", "transfer"), required=True)
    cli.add_argument("--timing", action="store_true", help="Time the selector on cached stock lists")
    args = cli.parse_args()
    print(json.dumps(run(args.public_root, args.study, timing=args.timing), sort_keys=True))
