"""Public SoniSpeech exposure study. No model, network or held-reference access.

Local:  python -B prime/chronological_dose.py --public-data-only prepare
Worker: python -B prime/chronological_dose.py --public-data-only verify --root dose

Send only the dose/ folder. Its standard manifest is the original 1,248
example specialist, in the exact original order. load() and select() also
support prefix studies, including exposure-matched repetition controls.
Keep the evaluation archives independent. See chronological-dose.md.
"""
import argparse
from collections import Counter, defaultdict
from hashlib import sha256
from itertools import zip_longest
import json
import os
from pathlib import Path
import re
import tarfile
import tempfile

PUBLIC = Path("/tmp/ls5k")
OUTPUT = PUBLIC / "chronological-dose"
DOSES = (24, 48, 96, 192, 384, 768, 1248)
ARMS = ("chronological", "repeat24", "repeat48", "diverse", "enrolled", "enrolled_native",
        "short_first", "specialist")
LEGACY = (
    ("../ls-soni-fit", "8619941e4ca1aad645d53c0261b39870ebb6afde950b86050f4366e5fca3ead2"),
    ("prime-train", "8bf7616d7f9ed1b222e85d4d70881c5e286750def76b28ed6b24b40caf970253"),
    ("prime-extra", "f83e7288b6f6461f1e470b03ffdd8ec046b2a9aceae7592dfbf19795a50f7bc2"),
)
MANIFEST = "778989042b6b7c8c2567f91bba6c9fd10c96a52aecb8f7379f46719f8f65d40e"
DATASET = "13da927d619d8eceeb23c8676bb18072e66afca01278346e977963e4146de479"
SPECIALIST = "8dbe2ba644ad3e8924a6cf8de0bfc98b4ee41e289ed6849cd0a3e95c6eac688b"
RESERVE = "f1aca49c40d5c6cbd3fba7a6cfabd2661bc41aabea685c12beb99a5dcf50c70a"
SUPPORT = "14f587097a73526a755f23d915a5f4b082c8398ab089f3afe705738b26a5464d"
NATIVE = "d108ed6e0ce615bb80ab173834ede736574cacbb221f92aba4f6657398a69fbb"
AUDIT = "be2a67f3242258815d4685898aa4d03b168cefbc78e933c1ba42d40cf80a28cd"
HISTORY = "bf141fcf3fbee8a08088bce6d49123ca63e5c971cf1f8efc65196c62b0cc15e0"
PLAN = "2ab269d3865a677117ea1862f0b9a03e00f80138fcfc779e2e2c2e0f35f38b8e"
CUES = "96739ef130712c0291976a099f8b06eec083432a1c52897c2437c0c92ddb2aa6"
SHORT = "147142e9a340aa532507513a87fdb2d47b495548e29670a3dcc8119b3cbb389b"
INVENTORY = "4c8f71d1921c44a09d3e2b1e3ac8026621b3875eb038c5402689ff9f9d3ff571"
REPORT = "0ed732dd8cb048066c49e0e1c7d589fbfa84d007dbfa8c5d5e5c336531c81d10"
INDEX = "157a1ad1367d502a7e1d6c7b880dd422a3cd83cfe3477ed105b731aa1d3fdc86"
COVERAGE = "bbc845b97a16fc478db6e17f974963dc366aa6e490cc7b8994211b5b03e6de00"
SOURCE = """Ruidong Zhang, Jiacheng Liu, François Guimbretière and Cheng Zhang (2026).
Data from SoniSpeech. Cornell University Library eCommons.
https://doi.org/10.7298/xjjr-9m85
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
One public speaker, silent train only. No audio. Noncommercial research.
Original transcript intervals, 25 Hz grayscale 88 x 88 mouth videos.
1,248 historical Vision clips, 24 support cues with smoothed and native
Vision views, 300 distinct MediaPipe training cues. No evaluation clips.
Session numbers and cue timestamps provide an exposure order, not dates.
Preserve attribution, source links and processing descriptions.
""".encode()


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def digest(data):
    return sha256(data).hexdigest()


def read(path, limit=3_000_000):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= limit,
            "Missing, linked or oversized input")
    return path.read_bytes()


def pinned(path, expected):
    data = read(path)
    require(digest(data) == expected, "Changed public metadata")
    return json.loads(data)


def aggregate(hashes):
    return digest(b"".join(bytes.fromhex(h) for h in hashes))


def words(row):
    return re.findall(r"\w+", row["reference"].casefold())


def normalized(row):
    return "".join(words(row)).replace("_", "")


def session(key):
    require(re.fullmatch("train_[0-9]{5}", key) and int(key[6:]) < 8000, "Invalid training ID")
    return int(key[6:]) // 50 + 1


def fingerprint(rows):
    """Same byte ordering as finetune.dataset. Repeated exposures are not a dataset."""
    h = sha256()
    for row in rows:
        h.update(bytes.fromhex(row["sha256"]) + sha256(row["reference"].encode()).digest())
    return h.hexdigest()


def chronological(row):
    return row["session"], row["start_ms"], row["id"]


def alternate(r):
    require(r["source"] == "support" and r.get("native_sha256"), "Missing native support view")
    path = Path(r["path"])
    return dict(r, view="native", sha256=r["native_sha256"], path=str(path.with_name("native_" + path.name)))


def select(rows, count, arm="chronological"):
    """One list of presentations. Never sort this list by length when defining a dose."""
    require(arm in ARMS and type(count) is int and count in DOSES, "Unknown exposure or arm")
    original = [r for r in rows if r["source"] == "specialist"]
    order = sorted(original, key=chronological)
    if arm == "specialist":
        require(count == 1248, "Historical specialist requires its entire original pool")
        order = original
    elif arm in ("repeat24", "repeat48"):
        size = int(arm[6:])
        require(len(order) >= size
                and len({r["session"] for r in order[:size]}) == 1, "Need a complete first-session baseline")
        order = order[:size] * ((count + size - 1) // size)
    elif arm == "diverse":
        sessions = defaultdict(list)
        for row in order:
            sessions[row["session"]].append(row)
        order = [row for group in zip_longest(*sessions.values()) for row in group if row is not None]
    elif arm in ("enrolled", "enrolled_native", "short_first"):
        support = [r for r in rows if r["source"] == "support"]
        require(len(support) == 24, "Expected all 24 historical enrollment clips")
        if arm == "enrolled_native":
            support = [alternate(r) for r in support]
        if arm == "short_first":
            short = sorted((r for r in rows if r["source"] == "short"), key=chronological)
            require(len(short) == 300, "Expected all 300 short training clips")
            order = short + order
        order = support + order
    require(len(order) >= count, "Insufficient presentations")
    return order[:count]


def unique(rows):
    """Cache each feature once, preserving the full repeated schedule for fitting."""
    seen = {}
    for row in rows:
        require(seen.setdefault(row["id"], row) == row, "Mixed views or altered label within one schedule")
    return list(seen.values())


def blocks(rows, count, arm="chronological"):
    """Contiguous 24-item updates for online experiments, without future examples."""
    ordered = select(rows, count, arm)
    for i in range(0, count, 24):
        yield ordered[i:i+24]


def coverage(rows):
    tokens = [words(r) for r in rows]
    vocabulary = Counter(word for chunk in tokens for word in chunk)
    return dict(presentations=len(rows), unique=len(unique(rows)), sessions=len({r["session"] for r in rows}),
                short=sum(5 <= len(w) <= 8 for w in tokens), words=sum(vocabulary.values()),
                vocabulary=len(vocabulary), singletons=sum(n == 1 for n in vocabulary.values()),
                frames=sum(r["frames"] for r in rows), cue_ms=sum(r["end_ms"]-r["start_ms"] for r in rows),
                views=dict(Counter(r["view"] for r in rows)), schedule_sha256=fingerprint(rows))


def summaries(rows):
    return {arm: {str(n): coverage(select(rows, n, arm)) for n in DOSES
                  if arm != "specialist" or n == 1248} for arm in ARMS}


def verify_separation(rows, held):
    ids = {r["id"] for r in rows}
    refs = {normalized(r) for r in rows}
    clips = [r["sha256"] for r in rows] + [r["native_sha256"] for r in rows if "native_sha256" in r]
    require(rows and len(ids) == len(rows) == len(refs) and "" not in refs and
            "train_01446" not in ids and all(r["role"] == "fit" and session(r["id"]) == r["session"]
                                            for r in rows), "Overlapping or invalid training prompts")
    require(len(clips) == len(set(clips)), "Repeated crop")
    require(all("reference" not in r for r in held) and ids.isdisjoint(r["id"] for r in held)
            and set(clips).isdisjoint(r["sha256"] for r in held), "Shared or unblinded checks")
    # Cornell's silent_train and silent_eval use independent session namespaces.
    groups = {(r["id"].split("_")[0], r["session"]) for r in rows}
    require(groups.isdisjoint((r["id"].split("_")[0], r["session"]) for r in held),
            "Training session used by a blinded check")
    require(len(groups) == len({(r["source"], r["session"]) for r in rows}), "Cross-source session reuse")


def historical_manifest(rows):
    return json.dumps([dict(id=r["id"], reference=r["reference"]) for r in rows
                       if r["source"] == "specialist"]).encode()


def validate(rows):
    require(digest(encode(rows)) == INDEX and digest(historical_manifest(rows)) == MANIFEST,
            "Unexpected ordered training cohort")
    require(Counter(r["source"] for r in rows) == {"specialist": 1248, "support": 24, "short": 300}
            and len({r["session"] for r in rows}) == 53 and fingerprint(rows[:1248]) == DATASET
            and aggregate(r["native_sha256"] for r in rows if r["source"] == "support") == NATIVE,
            "Incorrect specialist or support identity")
    require(digest(encode(summaries(rows))) == COVERAGE, "Unexpected exposure schedule")


def public_inputs(public):
    # No evaluation transcript files or later continued/manifest.json are consulted.
    original, paths = [], {}
    for folder, expected in LEGACY:
        labels = pinned(public / folder / "manifest.json", expected)
        original.extend(labels)
        for r in labels:
            paths[r["id"]] = public / folder / (r["id"] + ".gray")
    require(len(paths) == len(original) == 1248 and digest(json.dumps(original).encode()) == MANIFEST,
            "Original specialist manifest changed")
    reserve = pinned(public / "reserve/index.json", RESERVE)
    audit = pinned(public / "reserve/audit.json", AUDIT)
    require(digest(encode(reserve[:24])) == SUPPORT and audit["prior_train_ids"] == 1248
            and audit["prior_training_sessions"] == 28 and audit["historical_manifests"] == HISTORY
            and audit["test"]["clips"] == 200, "Unrecognized reserve exclusion audit")
    later = public / "frontier/conversation-mix"
    inv = pinned(later / "continued-blind/inventory.json", INVENTORY)
    accepted = [r for g in inv for r in g["rows"] if "excluded" not in r]
    require(len(accepted) >= 624, "Incomplete later inventory")
    held = reserve[24:] + [dict(r, session=session(r["id"])) for r in accepted[324:624]]
    require(len(held) == len({r["sha256"] for r in held}) == len({r["id"] for r in held}) == 500
            and [r["id"] for r in held[:200]] == [f"test_{i:05}" for i in range(800, 1000)]
            and len({r["session"] for r in held[200:]}) == 26, "Changed blind cohorts")
    # The frozen plan audited normalized uniqueness across 8,000 silent_train prompts
    # and excludes the sole train/eval match plus all historical and support sessions.
    plan = pinned(public / "conversation/plan.json", PLAN)
    require(plan["historical_sha256"] == HISTORY, "Training selection history mismatch")
    allowed = {f"train_{(s['session']-1)*50+p[0]:05}": p[-1] for s in plan["sessions"] for p in s["picks"]}
    archive = later / "conversation.tar"
    require(archive.is_file() and not archive.is_symlink(), "No initial conversation archive")
    with tarfile.open(archive, "r:") as tar:
        member = tar.getmember("conversation/manifest.json")
        require(member.isfile() and member.size < 100000, "Invalid initial conversation manifest")
        raw = tar.extractfile(member).read()
        require(digest(raw) == SHORT, "Wrong short training corpus")
        short = json.loads(raw)
    require(len(short) == 300 and [r["id"] for r in short] == [r["id"] for r in accepted[:300]]
            and all(allowed.get(r["id"]) == digest(r["reference"].encode()) for r in short)
            and all(r["id"] in allowed for r in held[200:]), "Unexpected short training or check sample")
    for r, meta in zip(short, accepted[:300], strict=True):
        r.update(sha256=meta["sha256"], frames=meta["frames"])
        # Read only the 300 approved training crop files by ID, never the other 324.
        paths[r["id"]] = later / "continued" / (r["id"] + ".gray")
    for r in reserve[:24]:
        paths[r["id"]] = public / "reserve/smoothed" / (r["id"] + ".gray")
    return [("specialist", original), ("support", reserve[:24]), ("short", short)], paths, held


def crop(path):
    raw = read(path, 375*7744)
    n, rest = divmod(len(raw), 7744)
    require(not rest and n >= 5, "Invalid grayscale frame count")
    return n, digest(raw)


def build(public):
    groups, paths, held = public_inputs(public)
    sessions = sorted({session(r["id"]) for name, records in groups for r in records})
    # Confirm disjointness before opening any training annotation.
    require(len(sessions) == 53 and not set(sessions).intersection(r["session"] for r in held[200:]),
            "Unexpected session or held annotation")
    raw = [read(public / f"reserve/silent_train_{s:03}.json") for s in sessions]
    require(aggregate(map(digest, raw)) == CUES, "Wrong original cue annotations")
    annotations = dict(zip(sessions, map(json.loads, raw), strict=True))
    records, links = [], {}
    for source, labels in groups:
        for label in labels:
            key = label["id"]
            number = session(key)
            cue = annotations[number][key]
            start, end = (round(1000 * cue[k]) for k in ("start", "end"))
            frames, sha = crop(paths[key])
            require(cue["transcript"] == label["reference"] and 0 <= start < end
                    and abs(round((end-start) / 40) - frames) <= 1
                    and (frames, sha) == (label.get("frames", frames), label.get("sha256", sha)),
                    "Cue, crop hash or timing mismatch")
            view = {"specialist": "native", "support": "smoothed", "short": "mediapipe"}[source]
            row = dict(id=key, role="fit", user="soni", cohort="soni", session=number, source=source,
                       view=view, reference=label["reference"], start_ms=start, end_ms=end,
                       frames=frames, sha256=sha, path=key + ".gray")
            links[row["path"]] = paths[key]
            if source == "support":
                path = public / "reserve/native" / row["path"]
                size, row["native_sha256"] = crop(path)
                require(size == frames, "Mismatched support views")
                links["native_" + row["path"]] = path
            records.append(row)
    verify_separation(records, held)
    return records, links


def load(root=Path("dose")):
    """Verified bank of 1,572 distinct train recordings, compatible with fewshot_study.features."""
    root = Path(root)
    require(root.is_dir() and not root.is_symlink(), "Missing public dose directory")
    rows = pinned(root / "index.json", INDEX)
    validate(rows)
    require(read(root / "manifest.json") == historical_manifest(rows) and read(root / "SOURCE.txt") == SOURCE,
            "Changed specialist labels or source credits")
    bank = [dict(r, path=str(root / r["path"])) for r in rows]
    extra = [alternate(r) for r in bank if r["source"] == "support"]
    paths = bank + extra
    names = {"manifest.json", "SOURCE.txt", "index.json"} | {Path(r["path"]).name for r in paths}
    require({p.name for p in root.iterdir()} == names, "Additional or missing dose files")
    for row in paths:
        require(crop(Path(row["path"])) == (row["frames"], row["sha256"]), "Changed training crop")
    return bank


def materialize(root, output, count, arm="chronological"):
    """Optional historical ft.dataset/evaluate-compatible labeled training folder."""
    require(not output.exists() and not output.is_symlink(), "Choose a fresh dose subset directory")
    rows = select(load(root), count, arm)
    require(len(unique(rows)) == len(rows), "Repetition needs an exposure schedule, not duplicate training files")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        ready = Path(tmp) / "ready"
        ready.mkdir()
        (ready / "SOURCE.txt").write_bytes(SOURCE)
        (ready / "manifest.json").write_bytes(json.dumps(
            [dict(id=r["id"], reference=r["reference"]) for r in rows]).encode())
        for r in rows:
            os.link(r["path"], ready / (r["id"] + ".gray"))
        ready.rename(output)
    return dict(arm=arm, dataset_sha256=fingerprint(rows), **coverage(rows))


def controls(public):
    """Validate only archived aggregates. No prediction or reference file is needed."""
    old = pinned(public / "frontier/conversation-mix/short-specialist.json", REPORT)
    require(old["specialist"] == SPECIALIST, "Wrong historical specialist")
    return {part: {arm: {k: value[k] for k in ("clips", "words", "errors", "exact")}
                   for arm, value in old[part]["scores"].items()} for part in ("all", "short")}


def prepare(public=PUBLIC, output=OUTPUT):
    require(not output.exists() and not output.is_symlink(), "Choose a fresh dose directory")
    rows, links = build(public)
    validate(rows)
    report = dict(index_sha256=INDEX, specialist_dataset_sha256=DATASET,
                  specialist_checkpoint_sha256=SPECIALIST, reserve_index_sha256=RESERVE,
                  later_inventory_sha256=INVENTORY, clips=len(rows), files=len(links),
                  video_bytes=sum(p.stat().st_size for p in links.values()), coverage=summaries(rows),
                  specialist_controls=controls(public))
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        ready = Path(tmp) / "ready"
        folder = ready / "dose"
        folder.mkdir(parents=True)
        (folder / "index.json").write_bytes(encode(rows))
        (folder / "manifest.json").write_bytes(historical_manifest(rows))
        (folder / "SOURCE.txt").write_bytes(SOURCE)
        for name, source in links.items():
            os.link(source, folder / name)
        # Verify through the worker path before publishing any link or manifest.
        require(summaries(load(folder)) == report["coverage"], "Worker order changed")
        (ready / "coverage.json").write_bytes(encode(report))
        ready.rename(output)
    return report


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    mode = cli.add_subparsers(dest="action", required=True)
    local = mode.add_parser("prepare")
    local.add_argument("--public", type=Path, default=PUBLIC)
    local.add_argument("--output", type=Path, default=OUTPUT)
    for name in ("verify", "subset"):
        job = mode.add_parser(name)
        job.add_argument("--root", type=Path, default=Path("dose"))
        if name == "subset":
            job.add_argument("--output", type=Path, required=True)
            job.add_argument("--count", type=int, choices=DOSES, required=True)
            job.add_argument("--arm", choices=ARMS, default="chronological")
    args = cli.parse_args()
    if args.action == "prepare":
        result = prepare(args.public, args.output)
        result = {k:v for k,v in result.items() if k not in ("coverage", "specialist_controls")}
    elif args.action == "verify":
        bank = load(args.root)
        result = dict(clips=len(bank), index_sha256=INDEX, coverage_sha256=digest(encode(summaries(bank))))
    else:
        result = materialize(args.root, args.output, args.count, args.arm)
    print(encode(result).decode())
