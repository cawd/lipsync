"""One-person TaL1 session transfer, stock base only, no prediction code.

Locally, with the public archives and original source MP4s in /tmp/ls5k:
    python -B prime/tal_sessions.py --public-data-only pack
Send only tal-sessions.tar. On the worker, extract in the current directory
and use reserve() to obtain 24 support and 82 unlabeled later recordings.
Score predictions locally with metrics(root, predictions, keys=..., contrasts=...).
No held transcripts, token targets or old beams belong on the worker.
"""
import argparse
from collections import Counter
from hashlib import sha256
from itertools import product
import json
import os
from pathlib import Path
import re
import struct
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = "ec0f257edd6e4576dda61f8fe219094fb3440b2bbf236724897394c9c4056e25"
INVENTORY = "e8ee7f06c4451ce01c0b9718b47fa680c384b19e0c377adb0d617597602eac4d"
CREDIT = "1b4df1d16bd7e0d625a2a3563bd499b6ab48f186991d0b78c42fc5f54660f6a1"
SELECTION = "1a110c27be1d28ab412d603b34106a5fc8976a6b12d1fccd4c03132797c0b24b"
FEW = "fc49a479914b8c27e10aed57f08bd5d595ec786cc0cf97e32246073e26518810"
VOICED = "599044d23bd217272e6d78ec75db39ae0d3b12fe2b6414a3b79d6167dc9ad7d1"
PHONE = "ed8582e5909f5654009d319e3be47723353cb42315da08bb566e6a58ac0d2744"
SONI = "58053ef9d7f1b57709b1cbd59edce46475e6e304af1eb9b4f919bb91a69f1ce9"
INDEX = "9ad6ccccc9857be971cc476a85320a41cb8843c940a49e93ab77689e6ee25c16"
SUPPORT = "c64a395e3e6ecc16681462838384aa9dcac9be0c0079a4dda8a80c90f131767b"
SOURCE = "a71ab48f08f52569259cca2681e30897e15890f8b4ebf4642a3e5ef8e6882dd7"
ANSWERS = "de8d8e98fed700d7358c658c660fa863584c9ec7d92e866de933a5373972df89"
DAYS = (3, 4, 5, 6)
# The first 10 day-two IDs balance both halves exactly on frames, words,
# 5–8-word count and day mix. See docs/research/second-speaker.md.
FIRST = (6, 8, 9, 10, 12, 15, 17, 19, 22, 23)


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def encode(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def checked(path, expected):
    require(path.is_file() and not path.is_symlink(), "Missing or linked public input")
    data = path.read_bytes()
    require(sha256(data).hexdigest() == expected, "Unexpected public input fingerprint")
    return data


def words(text):
    return re.findall(r"\w+", text.casefold())


def phrase(r):
    return "".join(words(r["reference"])).replace("_", "")


def day(r):
    return int(re.fullmatch(r"TaL1_day([1-6])(?:_no_vid_sync)?_\d{3}_x?sil", r["id"])[1])


def number(r):
    return int(r["id"].split("_")[-2])


def summary(rows):
    counts = [len(words(r["reference"])) for r in rows]
    return dict(clips=len(rows), frames=sum(r["frames"] for r in rows), words=sum(counts),
                short=sum(5 <= n <= 8 for n in counts), short_words=sum(n for n in counts if 5 <= n <= 8))


def select(rows):
    require(len(rows) == len({r["id"] for r in rows}) == len({r["sha256"] for r in rows}) == 132,
            "Incorrect TaL1 take inventory")
    by_day = {n: {number(r): r for r in rows if day(r) == n} for n in range(1, 7)}
    for n, group in by_day.items():
        require(group.keys() == set(range(4, 30 if n in (1, 6) else 24)), "Wrong TaL1 day")
    require(all(phrase(r) == phrase(by_day[6][k]) for k, r in by_day[1].items()),
            "Unmatched day-one and day-six prompt")
    support = []
    for first, second in (((6, 9), FIRST), ((7, 22), sorted(by_day[2].keys() - set(FIRST)))):
        half = [by_day[2][i] for i in second]
        for position, k in zip((2, 8), first, strict=True):
            half.insert(position, by_day[1][k])
        stats = summary(half)
        require((stats["clips"], stats["frames"], stats["words"], stats["short"]) == (12, 1613, 96, 8),
                "Unequal support doses")
        support.extend(half)
    known = {phrase(r) for r in support}
    held = sorted((r for r in rows if day(r) in DAYS and phrase(r) not in known), key=lambda r: r["id"])
    require({day(r) for r in support} == {1, 2} and len(held) == 82
            and len({phrase(r) for r in support + held}) == 106, "Overlapping or missing prompts")
    require(summary(held) == dict(clips=82, frames=13648, words=851, short=46, short_words=335),
            "Unexpected query denominators")
    return support, held


def timing(path, expected):
    """Reconstruct presentation order from the original MP4 tables, without decoding."""
    def boxes(data):
        while data:
            n, name = struct.unpack_from(">I4s", data)
            require(8 <= n <= len(data), "Malformed MP4")
            yield name, data[8:n]
            data = data[n:]

    require(path.is_file() and not path.is_symlink(), "Missing public MP4")
    movie = dict(boxes(memoryview(path.read_bytes())))[b"moov"]
    track, = (dict(boxes(v)) for name, v in boxes(movie) if name == b"trak")
    media = dict(boxes(track[b"mdia"]))
    table = dict(boxes(dict(boxes(media[b"minf"]))[b"stbl"]))
    ticks, duration = struct.unpack_from(">II", media[b"mdhd"], 12)
    groups, count, interval = struct.unpack_from(">III", table[b"stts"], 4)
    edit = dict(boxes(track[b"edts"]))[b"elst"]
    origin = struct.unpack_from(">I", edit, 12)[0]
    require(media[b"hdlr"][8:12] == b"vide" and table[b"stsd"][12:16] == b"avc1"
            and struct.unpack_from(">HH", table[b"stsd"], 40) == (320, 240)
            and groups == 1 and 60 <= ticks/interval < 61 and duration == count*interval
            and edit[0] == media[b"mdhd"][0] == table[b"ctts"][0] == 0, "Unexpected TaL video")
    shifts = [shift for repeats, shift in struct.iter_unpack(">II", table[b"ctts"][8:]) for _ in range(repeats)]
    pts = sorted(i * interval + shift - origin for i, shift in enumerate(shifts))
    require(pts == list(range(0, duration, interval)) and (pts[-1]*25 + ticks-1)//ticks == expected,
            "Production 25 Hz crop and source timing disagree")
    return count


def audit(public):
    if __package__:
        from .speaker_split import partitions, speaker
    else:
        from speaker_split import partitions, speaker
    tal = public / "tal"
    rows = json.loads(checked(tal / "manifest.json", MANIFEST))
    inventory = {r["id"]: r for r in json.loads(checked(tal / "inventory.json", INVENTORY))}
    broad = json.loads(checked(ROOT / "server/data/eval5k/selection.json", SELECTION))
    old = {r["id"]: r for r in broad["inputs"] if r["group"] == "tal"}
    few = json.loads(checked(public / "fewshot/few/index.json", FEW))
    voiced = json.loads(checked(public / "reserve/tal-all.json", VOICED))
    phone = json.loads(checked(public / "frontier/liptype/manifest.json", PHONE))
    soni = json.loads(checked(public / "pool/exclude.json", SONI))
    for r in rows:
        key = r["id"]
        item = inventory[key]
        require(old[key]["label"] == sha256(r["reference"].encode()).hexdigest() and
                old[key]["sha256"] == item["sha256"], "Mismatched earlier take")
        r.update(sha256=item["sha256"], frames=item["frames"])
    splits = partitions(rows)
    prior = {phrase(r) for r in splits["train"]}
    prior_ids = {r["id"] for r in splits["train"]}
    one = [r for r in rows if speaker(r["id"]) == "TaL1"]
    others = [r for r in rows if speaker(r["id"]) != "TaL1"]
    prompts = {phrase(r) for r in one}
    require(not prompts.intersection(phrase(r) for r in voiced + phone + soni)
            and not any(r["id"].startswith("TaL1_") for r in few), "Unexpected other public usage")
    frames = 0
    for row in one:
        path = public / "tal-work" / inventory[row["id"]]["source"]
        require(path.with_suffix(".txt").read_text(encoding="utf-8-sig").splitlines()[0].strip()
                == row["reference"], "Original prompt mismatch")
        frames += timing(path, row["frames"])
    supports, held = select(one)
    outside = [r for r in held if phrase(r) not in prior]
    require(len(outside) == 43 and summary(outside)["words"] == 400, "Wrong prior exposure")
    stats = dict(support=summary(supports), checks=summary(held), outside_555=summary(outside),
                 by_session={n: summary([r for r in held if day(r)==n]) for n in DAYS},
                 source_frames=frames, prior_silent_takes=sum(r["id"] in prior_ids for r in one),
                 prior_held_takes=sum(r["id"] in prior_ids for r in held),
                 prior_voiced_takes=sum(r["id"].startswith("TaL1_") for r in voiced[:5000]),
                 other_speaker_training=sum(speaker(r["id"]) != "TaL1" and phrase(r) not in prompts
                                            for r in splits["train"]),
                 other_speaker_shared_texts=len(prompts.intersection(phrase(r) for r in others)),
                 other_speaker_max=max(Counter(speaker(r["id"]) for r in others).values()))
    return supports, held, prior, stats


def material(public):
    fit, held, prior, stats = audit(public)
    source = checked(public / "tal/SOURCE.txt", CREDIT) + (
        b"Stock-only TaL1 transfer. Anonymous aliases, days 1 and 2 for support, days 3 to 6 for checks.\n"
        b"Excluded repeated prompts. Crops unchanged. Retain source credits. Noncommercial research.\n")
    index, local, originals = [], [], []
    for role, items in (("fit", fit), ("check", held)):
        for i, r in enumerate(items):
            alias = f"{role}_{i:03}"
            record = dict(id=alias, path=f"tal-sessions/{alias}.gray", role=role, user=str(day(r)),
                          cohort="tal1", session=day(r), view="tal", frames=r["frames"], sha256=r["sha256"])
            if role == "fit":
                record["reference"] = r["reference"]
            local.append(dict(id=alias, name=r["id"], reference=r["reference"], outside_555=phrase(r) not in prior))
            originals.append(public / "tal" / (r["id"] + ".gray"))
            index.append(record)
    return index, local, originals, source, stats


def split(rows):
    require(isinstance(rows, list) and len(rows) == 106 and sha256(encode(rows)).hexdigest() == INDEX,
            "Unverified session index")
    fit, held = rows[:24], rows[24:]
    require(sha256(encode(fit)).hexdigest() == SUPPORT and all(
        r["role"] == "fit" and r["reference"] and r["session"] in (1, 2) for r in fit),
        "Incorrect support")
    require(all(r["role"] == "check" and "reference" not in r and r["session"] in DAYS for r in held)
            and len({r["sha256"] for r in rows}) == 106, "Labeled or repeated checks")
    return fit, held


def reserve():
    """Worker-side API. The feature loader verifies file hashes as each split is opened."""
    root = Path("tal-sessions")
    require(not root.is_symlink(), "Linked reserve")
    checked(root / "SOURCE.txt", SOURCE)
    fit, held = split(json.loads(checked(root / "index.json", INDEX)))
    files = {r["path"]: 7744*r["frames"] for r in fit + held}
    require({str(f) for f in root.iterdir()} == set(files) | {"tal-sessions/index.json", "tal-sessions/SOURCE.txt"}
            and all(not Path(name).is_symlink() and Path(name).is_file() and Path(name).stat().st_size == size
                    for name, size in files.items()), "Incomplete or unblinded reserve")
    return fit, held


def pack(public, root):
    if __package__:
        from .speaker_split import write
    else:
        from speaker_split import write
    require(not root.exists() and not root.is_symlink(), "Choose a new public pack folder")
    rows, local, files, source, stats = material(public)
    split(rows)
    require(sha256(encode(local)).hexdigest() == ANSWERS and sha256(source).hexdigest() == SOURCE,
            "Unexpected public material")
    root.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
        staging = Path(tmp) / "ready"
        (staging / "sealed").mkdir(parents=True)
        (staging / "index.json").write_bytes(encode(rows))
        (staging / "SOURCE.txt").write_bytes(source)
        (staging / "sealed/manifest.json").write_bytes(encode(local))
        (staging / "audit.json").write_bytes(encode(stats))
        bundle = staging / "tal-sessions.tar"
        with tarfile.open(bundle, "x") as archive:
            write(archive, "tal-sessions/index.json", encode(rows))
            write(archive, "tal-sessions/SOURCE.txt", source)
            for row, path in zip(rows, files, strict=True):
                data = checked(path, row["sha256"])
                require(len(data) == row["frames"]*7744, "Bad crop length")
                write(archive, row["path"], data)
        expected = {"tal-sessions/index.json": INDEX, "tal-sessions/SOURCE.txt": SOURCE}
        expected.update({r["path"]: r["sha256"] for r in rows})
        with tarfile.open(bundle, "r:") as archive:
            for entry in archive:
                require(entry.isfile() and entry.name in expected and
                        sha256(archive.extractfile(entry).read()).hexdigest() == expected.pop(entry.name),
                        "Unexpected archive member")
        require(not expected, "Incomplete pack")
        import hashlib
        with bundle.open("rb") as stream:
            checksum = hashlib.file_digest(stream, "sha256").hexdigest()
        (staging / "tal-sessions.tar.sha256").write_text(f"{checksum}  tal-sessions.tar\n")
        staging.rename(root)
    return dict(archive_sha256=checksum, index_sha256=INDEX, **stats)


def reference_sets(root, held):
    local = json.loads(checked(root / "sealed/manifest.json", ANSWERS))[24:]
    require([r["id"] for r in held] == [r["id"] for r in local], "Wrong blinded query order")
    refs = [r["reference"] for r in local]
    counts = [len(words(s)) for s in refs]
    short = [i for i, n in enumerate(counts) if 5 <= n <= 8]
    require((len(refs), sum(counts), len(short), sum(counts[i] for i in short)) == (82, 851, 46, 335),
            "Unexpected session totals")
    return refs, short


def paired_change(paired, groups, counts, before, after):
    result = paired.compare(groups, counts, before, after)
    for key in ("improved", "hurt"):
        result["sessions_" + key] = result.pop("speakers_" + key)
    differences = [sum(b-a for g, a, b in zip(groups, before, after, strict=True) if g == n)
                   for n in sorted(set(groups))]
    flips = [sum(s*d for s, d in zip(signs, differences, strict=True))
             for signs in product((-1, 1), repeat=len(differences))]
    result.update(exact_sign_flip_p=sum(abs(x) >= abs(sum(differences)) for x in flips)/len(flips),
                  exact_gained=sum(y == 0 < x for x, y in zip(before, after, strict=True)),
                  exact_lost=sum(x == 0 < y for x, y in zip(before, after, strict=True)))
    return result


def metrics(root, predictions, *, keys, contrasts):
    """Local anonymous aggregates only. Keys are arm names, contrasts are (after, before)."""
    if __package__:
        from . import paired_report as paired
    else:
        import paired_report as paired
    root = Path(root)
    _, held = split(json.loads(checked(root / "index.json", INDEX)))
    keys, contrasts = tuple(keys), tuple(contrasts)
    require(keys and len(keys) == len(set(keys)) and set(predictions) == set(keys)
            and all(re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", k) for k in keys)
            and all(a in keys and b in keys and a != b for a, b in contrasts), "Unexpected prediction arms")
    for arm in predictions.values():
        require(isinstance(arm, list) and len(arm) == len(held) and all(
            isinstance(paths, list) and 1 <= len(paths) <= 3 and all(
                isinstance(p, str) and len(p) <= 2048 for p in paths) for paths in arm),
            "One to three ordered hypotheses required for every check")
    refs, short = reference_sets(root, held)
    labels = json.loads(checked(root / "sealed/manifest.json", ANSWERS))[24:]
    outside = [i for i, row in enumerate(labels) if row["outside_555"]]

    def report(indices):
        groups = [held[i]["session"] for i in indices]
        counts = [len(words(refs[i])) for i in indices]
        scores, costs, changes = {}, {}, {}
        sessions = {n: {} for n in sorted(set(groups))}
        for name in keys:
            def subset(picks):
                return paired.metrics([refs[i] for i in picks], [predictions[name][i] for i in picks])
            scores[name], costs[name] = subset(indices)
            for n in sessions:
                sessions[n][name], _ = subset([i for i in indices if held[i]["session"] == n])
        for a, b in contrasts:
            changes[f"{a}_vs_{b}"] = paired_change(paired, groups, counts, costs[b], costs[a])
        return dict(clips=len(indices), words=sum(counts), failures=0, scores=scores,
                    by_session=sessions, comparisons=changes)

    return dict(all=report(range(len(held))), short=report(short), outside_555=report(outside))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.add_argument("step", choices=("pack",))
    cli.add_argument("--public", type=Path, default=Path("/tmp/ls5k"))
    cli.add_argument("--output", type=Path, default=Path("/tmp/ls5k/tal-sessions"))
    args = cli.parse_args()
    os.umask(0o077)
    print(encode(pack(args.public, args.output)).decode())
