"""Public silent speech training. Keep canonical TaL validation and test splits."""
import hashlib
import json
import random
import re


def key(text):
    return re.sub(r"[\W_]+", "", text.casefold())


def validate_sources(primary, auxiliary):
    # Check disjointness before touching the model. Evaluation references
    # participate only in an exclusion list and never in the optimizer.
    reserved, hashes = set(), set()
    people = set()
    for folder, expected in ((primary.parent/"dev", 97), (primary.parent/"test", 101),
                             (primary, 555), (auxiliary, None)):
        items = json.loads((folder/"manifest.json").read_bytes())
        if not items or expected and len(items) != expected:
            raise ValueError("Unexpected public population")
        phrases, group = set(), set()
        for row in items:
            name, phrase = row["id"], key(row["reference"])
            if folder == auxiliary:
                if re.fullmatch(r"TaL(?:1_day[0-9]+(?:_no_vid_sync)?|80_[0-9]+[mf][a-z])_[0-9]+_aud", name):
                    if ("TaL1" if name.startswith("TaL1_") else name.split("_")[1]) not in train_people:
                        raise ValueError("Voiced example from an excluded speaker")
                elif not re.fullmatch(r"train_\d+", name):
                    raise ValueError("Unknown public training source")
            else:
                if not re.fullmatch(r"TaL(?:80|1)_[\w.-]+", name):
                    raise ValueError("Unknown TaL example")
                group.add("TaL1" if name.startswith("TaL1_") else name.split("_")[1])
            if not phrase or phrase in reserved:
                raise ValueError("Empty or overlapping public reference")
            path = folder/(name+".gray")
            if path.is_symlink():
                raise ValueError("Unexpected link")
            digest = hashlib.sha256(path.read_bytes()).digest()
            if digest in hashes:
                raise ValueError("Duplicate recording across splits")
            hashes.add(digest)
            phrases.add(phrase)
        if expected and (len(group) != (58 if expected == 555 else 12) or people & group):
            raise ValueError("Speaker overlap or incomplete split")
        if folder == primary:
            train_people = group
        reserved.update(phrases)
        people.update(group)


def epoch_rows(primary, extra, epoch, seed, quota):
    """Each TaL training example once, plus a rotating subset without replacement."""
    if not 0 < quota <= len(extra) or epoch < 1:
        raise ValueError("Invalid auxiliary sampling schedule")
    order = list(range(len(extra)))
    random.Random(seed + 1001).shuffle(order)
    start = (epoch - 1) * quota
    return list(primary) + [extra[order[i % len(order)]] for i in range(start, start + quota)]
