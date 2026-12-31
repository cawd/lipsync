"""Freeze a public SoniSpeech session transfer check without running a reader.

From the repository root, Python 3.11+:
    server/.venv/bin/python -B server/prime/session_reserve.py /tmp/ls5k/reserve prepare
    server/.venv/bin/python -B server/prime/session_reserve.py /tmp/ls5k/reserve crop
    server/.venv/bin/python -B server/prime/session_reserve.py /tmp/ls5k/reserve verify

prepare checks the historical public manifests, reconstructs TaL training
labels if missing, and fetches only public ZIP indexes, transcript entries
and eight named, silent, video-only MP4s (~608 MB). crop uses the original
paired Vision tool on 224 cues. Only stabilized images enter reserve.tar.
After the four training sessions finish, support can make a training-only
support.tar while crop continues. Both archives use the same reserve/ root.
Held references live separately in sealed/manifest.json, in test ID order.
Use only the tar files as model input. Like fewshot_pack, the user field
groups sessions for resampling. All eight sessions belong to one person.
The mixed prior has no SoniSpeech training. The specialist does.
"""
import argparse
import ast
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
from hashlib import sha256
import io
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tarfile
import tempfile
import zipfile
import zlib

if __package__:
    from .curve_pack import select as dose
    from .speaker_split import normalized
else:
    from curve_pack import select as dose
    from speaker_split import normalized

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from crop_replication import BITSTREAMS, SOURCES, SESSIONS as PAIRED
from soni_scale import SESSIONS as SCALE

# Byte lengths in crop_replication.BITSTREAMS order, not ZIP-number order.
TOTALS = (8550497550, 8551503948, 8551278490, 8543582800, 8542566085,
          8546333470, 8541812578, 8550503098, 8558571310)
ARCHIVES = dict(zip(BITSTREAMS, TOTALS, strict=True))
TAILS = "97c23d5b6e7e534b05029807ce4090c76f6f212a59035c2db6d524d8a2015855"
LABELS = "385e7dd0922d2077ad1c989def32fffba5705dfb2bba4910bd6bf12efdbe65d6"
HELD = "b675df8d3d77d9f73aedc7f8830f52286efb68fdee3ef878ef2ca7aed1a87678"
MOVIES = "483d671df54d45ffcc06369625b56cd5819e5be80a929fd29fed4321436e2dfe"
HISTORY = "bf141fcf3fbee8a08088bce6d49123ca63e5c971cf1f8efc65196c62b0cc15e0"
VISION = "5732c28769d59d5cca268bbd13624b685d3d4896d97e3244c52f69a7d6a28788"
AUDIT = "be2a67f3242258815d4685898aa4d03b168cefbc78e933c1ba42d40cf80a28cd"
TEST = (17, 18, 19, 20)
FIT = (137, 60, 73, 80)
# One from each session per round. Every extra four clips add 27 words.
LENGTHS = ((6, 7, 7, 7), (7, 6, 8, 6), (5, 8, 7, 7),
           (7, 7, 5, 8), (8, 5, 8, 6), (6, 8, 8, 5))
CREDIT = """Ruidong Zhang, Jiacheng Liu, François Guimbretière, Cheng Zhang (2026).
Data from SoniSpeech: A Large-Scale Open-Vocabulary Tri-Modal Dataset for
Wearable Silent Speech Interfaces. Cornell University Library eCommons.
https://doi.org/10.7298/xjjr-9m85
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
Noncommercial research. One speaker, frontal camera, prompted silent speech.
Silent train 137/060/073/080 for enrollment. Silent eval 017–020 held together.
No audio. Derivatives use timed cues, independent Vision tracking per cue,
stabilized grayscale 88 x 88 mouth crops and the 25 Hz production timeline.
"""


def require(ok, why):
    if not ok:
        raise ValueError(why)


def encode(data):
    return json.dumps(data, sort_keys=True, separators=(",", ":")).encode()


def digest(path):
    require(path.is_file() and not path.is_symlink(), f"Missing or linked input {path.name}")
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").digest()


def check(paths, expected):
    require(sha256(b"".join(digest(p) for p in paths)).hexdigest() == expected,
            f"Unexpected source fingerprint {expected[:8]}")


def publish(path, data):
    """Immutable results. A resumed run must agree byte for byte."""
    if path.exists():
        require(digest(path) == sha256(data).digest(), f"Changed file {path.name}")
        return
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with path.open("xb") as fp:
        fp.write(data)


class Tail(io.BytesIO):
    """Expose ZIP64 offsets without downloading the preceding 8 GB."""
    def __init__(self, data, total):
        super().__init__(data)
        self.base = total - len(data)

    def tell(self):
        return self.base + super().tell()

    def seek(self, n, whence=0):
        return self.base + super().seek(n - self.base if whence == 0 else n, whence)


def fetch(uid, offset, length):
    total = ARCHIVES[uid]
    require(0 < length <= 96 * 1024**2 and 0 <= offset <= total - length, "Invalid archive range")
    span = f"{offset}-{offset + length - 1}"
    url = f"https://ecommons.cornell.edu/server/api/core/bitstreams/{uid}/content"
    with tempfile.TemporaryDirectory() as tmp:
        headers, file = Path(tmp) / "headers", Path(tmp) / "payload"
        subprocess.run(["curl", "-q", "-fsSL", "--proto", "=https", "--retry", "2",
                        "--max-time", "180", "--max-filesize", str(length), "--range", span,
                        "--dump-header", headers, "-o", file, url], check=True)
        hdr = headers.read_text().strip().split("\n\n")[-1]
        require(re.match(r"HTTP/\S+ 206\b", hdr) and
                re.findall(r"(?mi)^content-range: *(.*)$", hdr) == [f"bytes {span}/{total}"]
                and file.stat().st_size == length, "Unexpected HTTP range")
        return file.read_bytes()


def catalog(work, online):
    files = {uid: work / f"{uid}.dir" for uid in sorted(ARCHIVES)}
    for uid, path in files.items():
        if online and not path.exists():
            publish(path, fetch(uid, ARCHIVES[uid] - 24576, 24576))
    check(files.values(), TAILS)
    entries = {}
    for uid, path in files.items():
        with zipfile.ZipFile(Tail(path.read_bytes(), ARCHIVES[uid])) as archive:
            for movie in archive.infolist():
                if not movie.filename.endswith("/video.mp4"):
                    continue
                stem = movie.filename.removesuffix("/video.mp4")
                mode, split, num = re.fullmatch(r"SoniSpeech_(silent|voiced)_(train|eval)/session_(\d{3})", stem).groups()
                key = f"{mode}_{split}_{num}"
                label = archive.getinfo(stem + "/transcript.json")
                require(key not in entries and label.header_offset == movie.header_offset +
                        58 + len(movie.filename) + movie.file_size, "Unexpected archive layout")
                entries[key] = uid, movie, label
    require(len(entries) == len({v.CRC for _, v, _ in entries.values()}) == 360, "Repeated source video")
    return entries


def member(uid, info):
    name = info.filename.encode()
    require(info.flag_bits == info.compress_type == 0 and info.file_size == info.compress_size,
            "Expected a stored ZIP member")
    raw = fetch(uid, info.header_offset, 58 + len(name) + info.file_size)
    payload = raw[58 + len(name):]
    require(raw[:4] == b"PK\x03\x04" and raw[30:30 + len(name)] == name and
            struct.unpack_from("<IIIHH", raw, 14) == (info.CRC, info.file_size, info.file_size, len(name), 28)
            and len(payload) == info.file_size and zlib.crc32(payload) == info.CRC,
            "Unexpected local ZIP header or CRC")
    return payload


def labels(work, entries, online):
    def read(key):
        path = work / (key + ".json")
        uid, _, info = entries[key]
        if online and not path.exists():
            publish(path, member(uid, info))
        raw = path.read_bytes()
        require(len(raw) == info.file_size and zlib.crc32(raw) == info.CRC, "Transcript CRC mismatch")
        return path

    with ThreadPoolExecutor(3) as pool:
        paths = list(pool.map(read, sorted(entries)))
    check(paths, LABELS)
    check([work / f"silent_eval_{n:03}.json" for n in TEST], HELD)
    result = {}
    for path in paths:
        mode, split, num = path.stem.split("_")
        offset = (int(num) - 1) * 50
        prefix = "test" if split == "eval" else "train"
        rows = json.loads(path.read_bytes())
        require(list(rows) == [f"{prefix}_{i:05}" for i in range(offset, offset + 50)], "Bad cue order")
        last = 0
        for key, item in rows.items():
            text, start, end = item["transcript"], item["start"], item["end"]
            require(normalized(text) and start >= last - .001 and 0 < end - start < 60, "Bad cue")
            last = end
            result.setdefault((mode, split), {})[key] = dict(id=key, session=int(num), reference=text,
                    start=start, end=end, words=len(re.findall(r"\w+", text.casefold())))
    return result


def tal_labels(work, public, online):
    path = work / "tal-all.json"
    if online and not path.exists():
        from tal_auxiliary import SOURCE, folders, restrictions, select
        users, blocked, _ = restrictions(public / "tal", [public / "pool/exclude.json"])
        with tempfile.TemporaryDirectory(dir=work) as tmp:
            for group, sessions in folders(users).items():
                folder = Path(tmp) / group
                folder.mkdir()
                subprocess.run(["rsync", "-rt", "--timeout=90", "--max-size=1024", "--chmod=Du+rwx,Fu+rw",
                                *(f"--include=/{s}/" for s in sessions), "--include=*_aud.txt", "--exclude=*",
                                SOURCE + group + "/core/", str(folder) + "/"], check=True, timeout=180)
            rows = [dict(id=k, reference=t) for k, t, _ in select(Path(tmp), users, blocked)]
            publish(path, json.dumps(rows, sort_keys=True).encode())
    return path


def history(work, public, online):
    pilot = ROOT / "server/data/prime-pilot"
    paths = [pilot / "data" / d / "manifest.json"
             for d in ("ls-soni-fit", "prime-train", "prime-extra", "ls-soni-test")]
    paths += [public.parent / "ls-fullface/manifest.json"]
    paths += [public / d / "manifest.json" for d in ("soni", "tal", "wild", "acted", "frontier/liptype")]
    paths += [public / "fewshot/few/index.json", ROOT / "server/data/eval5k/selection.json",
              public / "pool/exclude.json", tal_labels(work, public, online)]
    check(paths, HISTORY)
    fit, prime, extra, small, smoke, scale, tal, wild, acted, phone, few, selection, pool, voiced = (
        json.loads(p.read_bytes()) for p in paths)
    for group, rows in (("pooled/auxiliary", voiced[:5000]), ("night/newclips", voiced[5000:])):
        counts = Counter("TaL1" if r["id"].startswith("TaL1_") else r["id"].split("_")[1] for r in rows)
        require(counts == json.loads((pilot / f"{group}-by_speaker.json").read_bytes()), "TaL cohort changed")
    require(pool == fit + prime + extra + small + scale, "Pool manifest mismatch")
    prior = {r["id"]: normalized(r["reference"]) for r in pool + smoke}
    require(len(prior) == 1924 and all(prior.get(r["id"].removeprefix("silent_")) == normalized(r["reference"])
            for r in few if r["cohort"] == "soni"), "Historical SoniSpeech mismatch")
    texts = set(prior.values()) | {normalized(r["reference"]) for r in tal + wild + acted + phone + voiced + few}
    hashes = {r["sha256"] for r in selection["inputs"] + few}
    return prior, texts, hashes


def previous_sessions(entries, public, prior):
    """Resolve old split-specific source offsets, including train 017 vs eval 017."""
    data = ROOT / "server/data/prime-pilot/data"
    used = set()

    def lookup(split, number):
        key = f"silent_{split}_{number:03}"
        used.add(key)
        uid, v, label = entries[key]
        return uid, v.header_offset + 58 + len(v.filename), v.file_size, label.file_size, v.CRC, label.CRC

    for folder in ("prime-work", "extra-work"):
        records = json.loads((data / folder / "selected.json").read_bytes())
        for number, record in records.items():
            require(tuple(record) == lookup("train", int(number))[1:], "Prior training member changed")
    for n, record in SCALE.items():
        require(record[:4] == lookup("eval", n)[:4], "Prior evaluation member changed")
    # Read only the literal byte table. Importing the script would require PyAV.
    tree = ast.parse((ROOT / "scripts/import-sonispeech.py").read_bytes())
    early = next(ast.literal_eval(node.value) for node in tree.body
                 if isinstance(node, ast.Assign) and node.targets[0].id == "SESSIONS")
    for n, record in early.items():
        require(record[:2] == lookup("eval" if n in (5, 8, 11) else "train", n)[1:3],
                "Prior pilot member changed")
    expected = {f"silent_{'train' if k.startswith('train') else 'eval'}_{int(k[-5:]) // 50 + 1:03}"
                for k in prior}
    require(used == expected and not set(PAIRED).intersection(TEST), "Unexpected prior session")
    for row in dose(data / "prime-train", "train", 16, 10) + dose(public / "soni", "test", 10, 8):
        require(prior.get(row["id"]) == normalized(row["reference"]), "Unknown dose example")


def choose(groups):
    """Balance word counts, then favor new words and spellings using support text alone."""
    chosen, vocabulary, trigrams = [], set(), set()
    for lengths in LENGTHS:
        for session, length in zip(FIT, lengths, strict=True):
            candidates = [r for r in groups[session] if r["words"] == length and r not in chosen]
            require(candidates, "Incomplete support round")

            def rank(r):
                words = set(re.findall(r"\w+", r["reference"].casefold()))
                grams = {word[i:i+3] for word in words for i in range(len(word)-2)}
                return len(words - vocabulary), len(grams - trigrams), r["id"], words, grams

            winner = max(candidates, key=rank)
            _, _, _, words, grams = rank(winner)
            vocabulary.update(words)
            trigrams.update(grams)
            chosen.append(winner)
    return chosen


def select(release, prior, seen):
    train, test = release["silent", "train"], release["silent", "eval"]
    def text(r):
        return normalized(r["reference"])
    combined = train | test
    require(all(text(combined[key]) == ref for key, ref in prior.items()), "Prior public labels changed")
    old = {train[k]["session"] for k in prior if k in train}
    require(len(old) == 28 and not old.intersection(FIT), "Prior training session")
    held = [r for r in test.values() if r["session"] in TEST]
    blocked = seen | {text(r) for mode in ("silent", "voiced") for r in release[mode, "train"].values()}
    blocked.update(text(r) for mode in ("silent", "voiced")
                   for r in release[mode, "eval"].values() if r["session"] not in TEST)
    require(all(text(v) == text(release["voiced", "eval"][k]) for k, v in test.items()),
            "Different evaluation prompts between modes")
    require(len({text(r) for r in held}) == 200 and all(
        r["id"] not in prior and text(r) not in blocked for r in held), "Prior test exposure")
    # Never select on the reserved vocabulary. Whole-reference exclusion only.
    denied = seen | {text(r) for r in test.values()}
    groups = {}
    for r in train.values():
        if (r["session"] in old or r["session"] > 140 or not 5 <= r["words"] <= 8 or
                r["id"] in prior or text(r) in denied or not re.fullmatch(r"[A-Za-z' ,.!?]+", r["reference"])):
            continue
        groups.setdefault(r["session"], []).append(r)
    require(tuple(sorted(groups, key=lambda n: (-len(groups[n]), n))[:4]) == FIT, "Support sessions changed")
    fit = choose(groups)
    require(len({text(r) for r in fit}) == 24 and
            all(text(r) == text(release["voiced", "train"][r["id"]]) for r in fit), "Support ambiguity")
    return fit, held


def duration(data):
    """Require the pinned single-track 1080p 30 Hz format, without decoding video."""
    def boxes(data):
        while data:
            length, kind = struct.unpack_from(">I4s", data)
            require(8 <= length <= len(data), "Invalid MP4 box")
            yield kind, data[8:length]
            data = data[length:]

    moov = dict(boxes(data))[b"moov"]
    track, = (part for tag, part in boxes(moov) if tag == b"trak")
    mdia = dict(boxes(dict(boxes(track))[b"mdia"]))
    stbl = dict(boxes(dict(boxes(mdia[b"minf"]))[b"stbl"]))
    scale, ticks = struct.unpack_from(">II", mdia[b"mdhd"], 12)
    entries, frames, step = struct.unpack_from(">III", stbl[b"stts"], 4)
    require(mdia[b"mdhd"][0] == 0 and stbl[b"stsd"][12:16] == b"avc1" and
            struct.unpack_from(">HH", stbl[b"stsd"], 40) == (1920, 1080)
            and entries == 1 and scale == 30 * step and ticks == frames * step, "Unexpected video format")
    return ticks / scale


def cues(rows, limit):
    result = []
    for r in sorted(rows, key=lambda item: item["start"]):
        require(0 <= r["start"] < min(r["end"], limit) and r["end"] <= limit + 1/30,
                "Cue outside track")
        result.append(dict(id=r["id"], start=r["start"], end=min(r["end"], limit)))
    return result


def summarize(rows):
    return dict(clips=len(rows), words=sum(r["words"] for r in rows),
                milliseconds=round(1000 * sum(r["end"] - r["start"] for r in rows)))


def prepare(work, public, online):
    entries = catalog(work, online)
    prior, seen, hashes = history(work, public, online)
    previous_sessions(entries, public, prior)
    release = labels(work, entries, online)
    fit, held = select(release, prior, seen)
    short = [r for r in held if 5 <= r["words"] <= 8]
    require((summarize(held)["words"], len(short), summarize(short)["words"]) == (2866, 42, 286),
            "Reserved cohort changed")
    selected = {f"silent_{role}_{n:03}": [r for r in rows if r["session"] == n]
                for role, rows, sessions in (("train", fit, FIT), ("eval", held, TEST)) for n in sessions}
    paths = {key: work / (key + ".mp4") for key in sorted(selected)}
    for key, path in paths.items():
        uid, info, _ = entries[key]
        if online and not path.exists():
            publish(path, member(uid, info))
    check(paths.values(), MOVIES)
    sources = {}
    for key, path in paths.items():
        uid, info, _ = entries[key]
        data = memoryview(path.read_bytes())
        require(len(data) == info.file_size and zlib.crc32(data) == info.CRC, "Bad MP4 checksum")
        limit = duration(data)
        timing = cues(selected[key], limit)
        publish(work / (key + ".cues"), encode(timing))
        sources[key] = dict(bitstream=uid, member=info.filename, bytes=len(data), crc32=f"{info.CRC:08x}",
                            video_sha256=sha256(data).hexdigest(), track_seconds=limit,
                            labels_sha256=digest(path.with_suffix(".json")).hex(),
                            cues_sha256=sha256(encode(timing)).hexdigest(), clips=len(timing))
    for folder, rows in (("support", fit), ("sealed", held)):
        publish(work / folder / "manifest.json", encode([dict(id=r["id"], reference=r["reference"]) for r in rows]))
    publish(work / "sealed/short-ids.json", encode([r["id"] for r in short]))
    publish(work / "SOURCE.txt", CREDIT.encode())
    audit = dict(sources=sources, historical_manifests=HISTORY, transcripts=LABELS, held_transcripts=HELD,
                 video_checksums=MOVIES, swift_sources=VISION, historical_texts=len(seen),
                 historical_crop_hashes=len(hashes), prior_train_ids=sum(k.startswith("train_") for k in prior),
                 prior_eval_ids=sum(k.startswith("test_") for k in prior), prior_training_sessions=28,
                 distinct_archive_recordings=len(entries), test=summarize(held), short=summarize(short),
                 support={n: summarize(fit[:n]) for n in range(4, 25, 4)},
                 support_manifest=digest(work / "support/manifest.json").hex(),
                 reference_manifest=digest(work / "sealed/manifest.json").hex())
    require(sha256(encode(audit)).hexdigest() == AUDIT, "Frozen reserve changed")
    publish(work / "audit.json", encode(audit))
    print(json.dumps({k: audit[k] for k in ("support", "test", "short")}), flush=True)
    return selected, fit, held, hashes


def crop(work, selected):
    sources = [ROOT / s for s in SOURCES]
    check(sources, VISION)
    for directory in ("native", "smoothed", "tracking"):
        (work / directory).mkdir(mode=0o700, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        binary = Path(tmp) / "extract"
        subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", "-swift-version", "5",
                        "-target", "arm64-apple-macos15.0", *sources, "-o", binary], check=True)
        for key, rows in selected.items():
            report = work / "tracking" / (key + ".json")
            if report.exists():
                continue
            result = subprocess.run(["nice", "-n", "15", binary, work / (key + ".mp4"),
                                     work / (key + ".cues"), work], check=True, stdout=subprocess.PIPE)
            records = [json.loads(line) for line in result.stdout.splitlines()]
            require(sorted(r["id"] for r in records) == sorted(r["id"] for r in rows), "Incomplete crop")
            publish(report, encode(records))
            print(key, len(records), "attempts,", sum("error" in r for r in records), "failures", flush=True)


def index_rows(work, fit, held, reports, historical):
    records = {r["id"]: r for r in reports}
    require(len(reports) == len(records) == len(fit) + len(held)
            and records.keys() == {r["id"] for r in fit + held}, "Missing or repeated tracking record")
    index, seen = [], set(historical)
    for role, rows in (("fit", fit), ("check", held)):
        for row in rows:
            key = row["id"]
            require(re.fullmatch(("train" if role == "fit" else "test") + r"_\d{5}", key), "Bad ID")
            result, path = records[key], work / "smoothed" / (key + ".gray")
            item = dict(id=key, role=role, session=row["session"], user=str(row["session"]),
                        view="smoothed", cohort="soni")
            if role == "fit":
                item["reference"] = row["reference"]
            if "error" in result:
                require(role == "check" and not path.exists(), "Missing support or stale failed crop")
                item.update(path=None, frames=0, sha256=None)
            else:
                frames = result["smoothed"]
                require(5 <= frames <= 375 and result["native"] == frames and
                        path.stat().st_size == 7744 * frames, "Bad crop length")
                sha = digest(path).hex()
                require(sha not in seen, "Repeated public recording")
                seen.add(sha)
                item.update(path="reserve/" + path.name, frames=frames, sha256=sha)
            index.append(item)
    return index


def pack(work, selected, fit, held, hashes, build):
    reports = [r for key in selected for r in json.loads((work / "tracking" / (key + ".json")).read_bytes())]
    index = index_rows(work, fit, held, reports, hashes)
    payload = encode(index)
    source = dict((r["path"], work / "smoothed" / (r["id"] + ".gray")) for r in index if r["path"])
    target = work / ("reserve.tar" if held else "support.tar")
    manifest = work / ("index.json" if held else "support/index.json")
    if build and not target.exists():
        with tempfile.TemporaryDirectory(dir=work) as tmp:
            staging = Path(tmp) / target.name
            with tarfile.open(staging, "x") as archive:
                def write(name, data):
                    entry = tarfile.TarInfo(name)
                    entry.mode, entry.size = 0o600, len(data)
                    archive.addfile(entry, io.BytesIO(data))
                write("reserve/index.json", payload)
                write("reserve/SOURCE.txt", CREDIT.encode())
                for name, path in source.items():
                    write(name, path.read_bytes())
            staging.rename(target)
    expected = {"reserve/index.json": sha256(payload).hexdigest(),
                "reserve/SOURCE.txt": sha256(CREDIT.encode()).hexdigest()}
    expected.update({r["path"]: r["sha256"] for r in index if r["path"]})
    with tarfile.open(target, "r:") as archive:
        for entry in archive:
            require(entry.isfile() and entry.name in expected and
                    hashlib.file_digest(archive.extractfile(entry), "sha256").hexdigest() == expected.pop(entry.name),
                    "Unexpected archive member")
    require(not expected, "Incomplete reserve archive")
    sidecar = target.with_suffix(".tar.sha256")
    checksum = f"{digest(target).hex()}  {target.name}\n".encode()
    if build:
        publish(manifest, payload)
        publish(sidecar, checksum)
    require(digest(manifest) == sha256(payload).digest() and sidecar.read_bytes() == checksum, "Reserve changed")
    print("index SHA-256", sha256(payload).hexdigest(), "failed checks", len(index) - len(source), flush=True)


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("work", type=Path)
    cli.add_argument("step", choices=("prepare", "audit", "support", "crop", "verify"))
    cli.add_argument("--public", type=Path, default=Path("/tmp/ls5k"))
    args = cli.parse_args()
    os.umask(0o077)
    work = args.work.resolve()
    require(not work.is_relative_to(ROOT), "Keep recorded material out of the repository")
    work.mkdir(mode=0o700, parents=True, exist_ok=True)
    selected, fit, held, hashes = prepare(work, args.public.resolve(), args.step == "prepare")
    if args.step == "crop":
        crop(work, selected)
    if args.step == "support":
        training = {k: rows for k, rows in selected.items() if k.startswith("silent_train_")}
        pack(work, training, fit, [], hashes, True)
    if args.step in ("crop", "verify"):
        pack(work, selected, fit, held, hashes, args.step == "crop")


if __name__ == "__main__":
    main()
