"""Offline public near-match and true repeat probes. Never runs a reader.

    python -B server/prime/contrast_pairs.py --public-data-only prepare
    python -B server/prime/contrast_pairs.py --public-data-only verify
    python -B server/prime/contrast_pairs.py --public-data-only inventory

Read docs/research/contrast-pairs.md before comparing the strata.
"""
import argparse
from collections import Counter, defaultdict
from hashlib import sha256
import json
import os
from pathlib import Path
import re
from tempfile import TemporaryDirectory

if __package__:
    from . import change_pairs as base, open_memory as phone
else:
    import change_pairs as base
    import open_memory as phone

require, read, encode = base.require, base.read, base.encode
CONTINUED = "93214e488c7fc19fc039c0f0d32fd55c25cebe656b8e0c79fcc3494ef301a868"
CUES = "6876141b7c06e452a09df604e0be5d8d211a732e0a2814f74657517ff1850f4b"
SONI = "dd0f289fadbc652b247b2fd7756a5b513fd498c573dcc4a88d7a11b4bf6d280c"
PHONE_NOTICE = "7f7695a3ceeea8d1dc9bb6c127175dbf2e61c3b3c8bfe1b9c90b253e29509fe5"
BLIND = "95908c018c6c87c5fa37cacf77063281218f2415a1c0a816844ea9724252cac4"
KEY = "caa6559eb4288e82bc4af069efd202a9ddbb7e3860455932b872196d012e2e9d"
NEG = set("not no never neither nor nothing nobody without cannot".split())
NUM = set(("one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen "
           "sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety "
           "hundred thousand million billion").split())
# Text review after selection. Both sides contain different explicit first names.
NAMES = {"train_01067", "train_01187", "train_05590", "train_05066",
         "train_00986", "train_05512", "train_05944", "train_03021"}


def tokens(text):
    return tuple(re.findall(r"[a-z0-9]+(?:'[a-z]+)*", text.casefold().replace("’", "'")))


def spans(refs, width=4, keep=3, session=None):
    """Mask one contiguous interval. Trim shared words from both boundaries."""
    slots = defaultdict(list)
    found = {}
    for key in sorted(refs):
        words = tokens(refs[key])
        n = len(words)
        for size in range(min(width, n-keep)+1):
            for i in range(n-size+1):
                context = words[:i] + (None,) + words[i+size:]
                right = words[i:i+size]
                for other, left in slots[context]:
                    if left == right or session and session(key) == session(other):
                        continue
                    if left and right and (left[0] == right[0] or left[-1] == right[-1]):
                        continue
                    found[other, key] = n-size, left, right
                slots[context].append((key, right))
    return found


def marker(span, negative):
    def marked(words):
        if negative:
            return tuple(w for w in words if w.endswith("n't") or w in NEG)
        return tuple(w for w in words if w.isnumeric() or w in NUM)
    return marked(span[1]) != marked(span[2])


def color(pairs, locked):
    """Two-color sessions. Later checks are always on the query side."""
    graph = defaultdict(set)
    for a, b in [("", base.session(k)) for k in locked] + [
            (base.session(k), base.session(v)) for k, v in pairs]:
        graph[a].add(b)
        graph[b].add(a)
    side = {}
    for seed in sorted(graph):
        if seed in side:
            continue
        side[seed] = 0
        queue = [seed]
        while queue:
            node = queue.pop()
            for other in graph[node]:
                if other not in side:
                    side[other] = 1 - side[node]
                    queue.append(other)
                elif side[other] == side[node]:
                    return None
    return side


def disjoint(matches, locked):
    """Greedy selection on texts and IDs only. Never use motion or predictions."""
    def priority(edge):
        span = matches[edge]
        width = max(map(len, span[1:]))
        return (not (marker(span, True) or marker(span, False)), span[0] < width,
                width, -span[0], sorted(edge))

    plan, used = [], set()
    for pair in sorted(matches, key=priority):
        if not used.intersection(pair) and color(plan+[pair], locked) is not None:
            plan.append(pair)
            used.update(pair)
    side = color(plan, locked)
    for a, b in plan:
        saved, query = (a, b) if side[base.session(a)] == 0 else (b, a)
        yield saved, query, matches[a, b]


def checked(path, pin):
    raw = read(path)
    require(sha256(raw).hexdigest() == pin, "Changed public input")
    return raw


def voiced_inventory(public):
    """Count local text leads without treating unavailable video as playable."""
    sources = (
        ("tal80", "reserve/tal-all.json", "599044d23bd217272e6d78ec75db39ae0d3b12fe2b6414a3b79d6167dc9ad7d1"),
        ("crema", "acted/manifest.json", "bcb3bf2a1cc33a8b6527840e41b6b89532fdec986f53ba103fcbe78a20ba242e"),
        ("wild", "wild/manifest.json", "71522a2ed405fcaa237676fa11ea56a4bdd3e4f670badc8f429c4129f438e8d2"),
    )
    summary = {}
    for name, file, pin in sources:
        records = json.loads(checked(public/file, pin))
        refs = {r["id"]: r["reference"] for r in records
                if name != "tal80" or r["id"].startswith("TaL80_")}
        matches = spans(refs)
        if name != "wild":
            field = int(name == "tal80")
            matches = {(a, b) for a, b in matches if a.split("_")[field] == b.split("_")[field]}
        summary[name] = dict(texts=len(refs), candidates=len(matches))
        if name == "tal80":
            def available(key):
                _, speaker, prompt, tag = key.split("_")
                return (public / "tal-work/TaL80" / speaker / f"{prompt}_{tag}.mp4").is_file()

            summary[name].update(people=len({a.split("_")[1] for a, _ in matches}),
                                 cached_pairs=sum(available(a) and available(b) for a, b in matches))
    return summary


def soni(public):
    refs, earlier = base.public_data(public)
    folders = {}
    for folder, pin in base.MANIFESTS.items():
        if folder != "conversation":
            for row in json.loads(checked(public / folder / "manifest.json", pin)):
                folders[row["id"]] = public / folder
    later = public / "frontier/conversation-mix/continued"
    rows = json.loads(checked(later / "manifest.json", CONTINUED))
    extra = {row["id"]: row["reference"] for row in rows[-300:]}
    sessions = sorted({base.session(k) for k in extra})
    require(len(extra) == 300 and len(sessions) == 26 and
            set(sessions).isdisjoint(map(base.session, refs)), "Overlapping later sessions")
    raw = [read(public / "reserve" / (s+".json")) for s in sessions]
    require(base.digest(raw) == CUES, "Changed later annotations")
    cues = {k: v for file in raw for k, v in json.loads(file).items()}
    require(all(cues[k]["transcript"] == t for k, t in extra.items()), "Changed later prompts")
    refs.update(extra)
    require(len({tokens(t) for t in refs.values()}) == len(refs), "Repeated prompt")
    pool = {k: t for k, t in refs.items() if k not in earlier and not t.rstrip().endswith(("-", "–", "—"))}
    matches = spans(pool, session=base.session)
    plan = list(disjoint(matches, extra))
    require((len(pool), len(matches), len(plan)) == (2492, 120, 59), "Changed SoniSpeech panel")
    labels, queries = [], {}
    for a, b, span in plan:
        width = max(map(len, span[1:]))
        labels.append(a)
        tags = ["later" if b in extra else "historical",
                "half_shared" if span[0] >= width else "short_anchor", f"width_{width}"]
        if marker(span, True):
            tags.append("negation_marker")
        if marker(span, False):
            tags.append("quantity_marker")
        if b in NAMES:
            tags.append("changed_name")
        queries[b] = a, tags
    ids = sorted(labels + list(queries))
    pixels = {k: read(folders.get(k, later) / (k+".gray")) for k in ids}
    require(base.digest(pixels[k] for k in ids) == SONI and
            {sha256(v).digest() for v in pixels.values()}.isdisjoint(sha256(v).digest() for v in earlier.values()),
            "Wrong crops or earlier recording reused")
    require(NAMES <= queries.keys(), "Changed name subset")
    return labels, queries, refs, pixels, base.NOTICE


def phones(public):
    """One saved template per connected component. Use the other takes as queries."""
    folder = public / "frontier/liptype"
    notice = checked(folder / "SOURCE.txt", PHONE_NOTICE).decode()
    refs, inventory, groups = phone.phone(folder, "dev")
    for _, (saved, checks) in sorted(groups.items()):
        matches = spans({k: refs[k] for k in saved}, width=3, keep=2)
        if not matches:
            continue
        neighbors = defaultdict(set)
        for a, b in matches:
            neighbors[a].add(b)
            neighbors[b].add(a)
        owner, enroll = {}, []
        for k in sorted(neighbors, key=lambda k: inventory[k]["sha256"]):
            if refs[k] in owner:
                continue
            enroll.append(k)
            group = {k} | neighbors[k]
            require(all(neighbors[v] | {v} == group for v in group), "Non-clique phone template")
            owner.update({refs[v]: k for v in group})
        targets = {k: (owner[refs[k]], ["repeat" if refs[owner[refs[k]]] == refs[k] else "changed"])
                   for k in checks if refs[k] in owner}
        require(Counter(refs[k] for k in targets) == Counter({v: 2 for v in owner}), "Missing repeated take")
        pixels = {k: checked(folder / (k+".gray"), inventory[k]["sha256"]) for k in enroll+list(targets)}
        yield enroll, targets, refs, pixels, notice


def write_panel(folder, enrolled, queries, refs, pixels, notice):
    require(enrolled and len(enrolled) <= 96 and queries and set(enrolled).isdisjoint(queries)
            and len({tokens(refs[k]) for k in enrolled}) == len(enrolled), "Overlapping library")
    require(set(pixels) == set(enrolled) | set(queries)
            and all(not len(p)%7744 and 5 <= len(p)//7744 <= 375 for p in pixels.values()), "Invalid crop")
    hashes = {k: sha256(p).digest() for k, p in pixels.items()}
    require(len(set(hashes.values())) == len(hashes), "Reused recording")
    saved, checks = (sorted(keys, key=hashes.get) for keys in (enrolled, queries))
    labels = [tokens(refs[k]) for k in saved]
    folder.mkdir(mode=0o700)
    manifest, key = [], []
    for i, k in enumerate(saved + checks):
        (folder / f"{i}.gray").write_bytes(pixels[k])
        library = i < len(saved)
        manifest.append(dict(index=i, enrollment=library, phrase=refs[k] if library else "", beams=[]))
        if not library:
            owner, tags = queries[k]
            require((tokens(refs[k]) in labels) == ("repeat" in tags)
                    and (("repeat" not in tags) or refs[owner] == refs[k]), "Incorrect repeat status")
            key.append(dict(index=i, reference=refs[k], counterpart=saved.index(owner), strata=tags))
    (folder / "SOURCE.txt").write_text(notice)
    (folder / "repeat.json").write_bytes(encode(manifest))
    return key


def prepare(public, root):
    require(not root.exists() and not root.is_symlink(), "Use a new output folder")
    root.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with TemporaryDirectory(dir=root.parent) as tmp:
        dest = Path(tmp)/"packet"
        blind, sealed = dest/"blind", dest/"sealed"
        blind.mkdir(parents=True, mode=0o700)
        sealed.mkdir(mode=0o700)
        answers = [write_panel(blind/"00", *soni(public))]
        for n, panel in enumerate(phones(public), 1):
            answers.append(write_panel(blind/f"{n:02}", *panel))
        (sealed/"key.json").write_bytes(encode(answers))
        verify(dest)
        dest.rename(root)


def fingerprint(root):
    blind = root / "blind"
    dirs = [blind / f"{i:02}" for i in range(4)]
    require(not blind.is_symlink() and set(blind.iterdir()) == set(dirs)
            and all(p.is_dir() and not p.is_symlink() for p in dirs), "Unexpected panel folder")
    return base.digest(bytes.fromhex(base.fingerprint(p)) for p in dirs)


def packets(root):
    """Arguments for native_memory.run. This function has no answer-key access."""
    require(fingerprint(root) == BLIND, "Changed public query packet")
    out = []
    for i in range(4):
        folder = root / "blind" / f"{i:02}"
        rows = json.loads(read(folder / "repeat.json"))
        n = sum(r["enrollment"] for r in rows)
        out.append((folder, n, len(rows)-n))
    return out


def verify(root):
    packets(root)
    return json.loads(checked(root/"sealed/key.json", KEY))


def score(root, records):
    """Aggregate concatenated results after recognition, preserving panel order."""
    if __package__:
        from . import native_memory
    else:
        import native_memory
    answers = verify(root)
    require(len(records) == sum(map(len, answers)), "Missing query results")
    totals = defaultdict(Counter)
    cursor = 0
    for panel, rows in enumerate(answers):
        folder = root / "blind" / f"{panel:02}"
        labels = [r["phrase"] for r in json.loads(read(folder/"repeat.json")) if r["enrollment"]]
        n = len(labels)
        for answer in rows:
            rec = records[cursor]
            cursor += 1
            require(rec["index"] == answer["index"] and len(rec["removing"]) == n and rec["beams"]
                    and all(type(i) is int and -1 <= i < n for i in
                            [rec["legacy"], rec["manual"], rec["automatic"], rec["nearest"], *rec["removing"]]),
                    "Incomplete or misordered result")
            counts = native_memory.score(labels, [answer["reference"]], [rec])
            target = answer["counterpart"]
            counts.update(nearest_pair=int(rec["nearest"] == target),
                          automatic_pair=int(rec["automatic"] == target),
                          manual_pair=int(rec["manual"] == target))
            if panel == 0:
                for tag in ["all", *answer["strata"]]:
                    totals["soni_" + tag].update(counts)
            else:
                status, = answer["strata"]
                totals[f"phone_{status}"].update(counts)
                totals[f"phone_{panel:02}_{status}"].update(counts)
    return {k: dict(totals[k]) for k in sorted(totals)}


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", action="store_true", required=True)
    parser.add_argument("--public", type=Path, default=Path("/tmp/ls5k"))
    parser.add_argument("--output", type=Path, default=Path("/tmp/ls5k/contrast-pairs/packet"))
    parser.add_argument("action", choices=["prepare", "verify", "inventory"])
    args = parser.parse_args()
    if args.action == "inventory":
        print(json.dumps(voiced_inventory(args.public), sort_keys=True))
        raise SystemExit
    if args.action == "prepare":
        prepare(args.public, args.output)
    answers = verify(args.output)
    print(json.dumps([dict(queries=len(g), strata=Counter(t for r in g for t in r["strata"]))
                      for g in answers], sort_keys=True))
