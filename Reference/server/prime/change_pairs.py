"""Build blinded saved-phrase negatives from public SoniSpeech development data.

    python -B server/prime/change_pairs.py --public-data-only prepare
    python -B server/prime/change_pairs.py --public-data-only verify

No model, app, network or prediction archive is used. See change-pairs.md for
the scoring interface. Only a numbered subdirectory of blind/ enters a reader.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import tarfile
from tempfile import TemporaryDirectory


MANIFESTS = {
    "prime-train": "8bf7616d7f9ed1b222e85d4d70881c5e286750def76b28ed6b24b40caf970253",
    "prime-extra": "f83e7288b6f6461f1e470b03ffdd8ec046b2a9aceae7592dfbf19795a50f7bc2",
    "../ls-soni-fit": "8619941e4ca1aad645d53c0261b39870ebb6afde950b86050f4366e5fca3ead2",
    "reserve/support": "69b6f6dbf1d975d0f52ba8216428c1419b8246879c426210a256081f17668673",
    "soni": "17a8839319ab1ac75190a0ce3fc8f61f43d8d4856e45ff6e7359dc85717c9b08",
    "conversation": "147142e9a340aa532507513a87fdb2d47b495548e29670a3dcc8119b3cbb389b",
}
CUES = "52fbd9179346d17a302793b69c42a1f6ba68b9e186c4d29c6debdb6b3359902b"
PIXELS = "478ca676ebd380efef50b4ed0f36d7b756f1bf571e355a36ce64a5c4d2dc75a0"
BLIND = "2b7b928fcc8879191e95587c6a2d02e2ff6feb647c78c05b3604dd987ca31bba"
KEY = "ac17656103192cf2ea36906d52b50257f3e2a918af6345443c7c7ea4e4d57f85"
NOTICE = """Ruidong Zhang, Jiacheng Liu, François Guimbretière and Cheng Zhang (2026).
Data from SoniSpeech. Cornell University Library eCommons.
https://doi.org/10.7298/xjjr-9m85
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
Noncommercial research only. One public speaker, silent train and historical
silent eval sessions 001–016. No audio. Timed 25 Hz Vision and MediaPipe
88 x 88 grayscale mouth crops, selected by text and renumbered for replay.
"""
# Ordered enrollment, query, text contrast. No reverse orientation. Train
# is preferred on the left, with whole sessions confined to one side.
PLAN = (
    ("test_00166", "test_00476", "address"),
    ("train_06264", "test_00468", "address"),
    ("train_06621", "test_00474", "name"),
    ("train_03328", "test_00494", "name"),
    ("train_02140", "test_00566", "name"),
    ("train_01689", "test_00696", "name"),
    ("train_02747", "train_04916", "emotion"),
    ("train_07986", "test_00605", "omitted_name"),
    ("train_00371", "test_00337", "omitted_name"),
    ("train_04818", "train_03048", "longer"),
    ("train_04809", "test_00086", "longer"),
    ("train_00846", "test_00650", "longer"),
    ("test_00190", "test_00580", "longer"),
    ("test_00749", "test_00318", "longer"),
)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def encode(row):
    return json.dumps(row, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def read(path):
    require(path.is_file() and not path.is_symlink(), "Missing or linked input")
    return path.read_bytes()


def digest(chunks):
    return sha256(b"".join(sha256(b).digest() for b in chunks)).hexdigest()


def session(key):
    require(re.fullmatch(r"(?:test|train)_\d{5}", key), "Unexpected cue ID")
    n = int(key[-5:]) // 50 + 1
    mode = "eval" if key.startswith("test") else "train"
    require(n <= (16 if mode == "eval" else 160), "Outside historical sessions")
    return f"silent_{mode}_{n:03}"


def changes(refs):
    """All one-token replacements or single contiguous insertions/deletions.

    Keep apostrophes, require four unchanged tokens, omit cut-off prompts.
    """
    phrases = {}
    for key, text in refs.items():
        if text.rstrip().endswith(("-", "–", "—")):
            continue
        tokens = tuple(re.findall(r"[a-z0-9]+(?:'[a-z]+)*", text.casefold().replace("’", "'")))
        require(tokens and tokens not in phrases, "Repeated or empty prompt")
        phrases[tokens] = key
    found, slots = {}, {}
    for tokens, key in phrases.items():
        for i in range(len(tokens)):
            if len(tokens) >= 5:
                masked = tokens[:i] + (None,) + tokens[i+1:]
                for other in slots.setdefault(masked, []):
                    found[tuple(sorted((key, other)))] = "replace"
                slots[masked].append(key)
            for j in range(i+1, min(len(tokens), i+len(tokens)-4)+1):
                other = phrases.get(tokens[:i] + tokens[j:])
                if other:
                    found[tuple(sorted((key, other)))] = "single" if j == i+1 else "longer"
    return found


def checked_plan(plan, refs, pixels):
    ids = [key for a, b, _ in plan for key in (a, b)]
    require(len(set(ids)) == len(ids) and set(ids) == set(pixels), "Reused take")
    require(not {session(a) for a, _, _ in plan} & {session(b) for _, b, _ in plan},
            "Session crosses roles")
    require(len({tuple(re.findall(r"\w+", refs[k].casefold())) for k in ids}) == len(ids),
            "Normalized text overlap")
    require(len({sha256(b).digest() for b in pixels.values()}) == len(ids), "Pixel overlap")
    require(all(len(b) % 7744 == 0 and 5 <= len(b)//7744 <= 375 for b in pixels.values()), "Bad crop")
    expected = {}
    for a, b, kind in plan:
        expected[tuple(sorted((a, b)))] = {"omitted_name": "single", "longer": "longer"}.get(kind, "replace")
    require(changes(refs) == expected, "Change inventory mismatch")


def public_data(public):
    """Read only historical labeled pools. The short-transfer test is excluded."""
    path = public / "frontier/conversation-mix/conversation.tar"
    require(path.is_file() and not path.is_symlink(), "Missing initial conversation archive")
    refs, pixels = {}, {}
    selected = {k for a, b, _ in PLAN for k in (a, b)}
    with tarfile.open(path, "r:") as archive:
        def member(name):
            entry = archive.getmember("conversation/" + name)
            require(entry.isfile() and entry.size <= 375*7744, "Invalid archive entry")
            return archive.extractfile(entry).read()

        for folder, expected in MANIFESTS.items():
            def load(name):
                return member(name) if folder == "conversation" else read(public / folder / name)

            raw = load("manifest.json")
            require(sha256(raw).hexdigest() == expected, "Changed public manifest")
            for row in json.loads(raw):
                k = row["id"]
                require(k not in refs and k.startswith("test_" if folder == "soni" else "train_"),
                        "Duplicate ID or wrong partition")
                refs[k] = row["reference"]
                if k in selected:
                    pixels[k] = load(k + ".gray")
    require(len(refs) == 2222 and selected == set(pixels), "Incomplete source pool")
    sessions = sorted({session(k) for k in refs})
    raw = [read(public / "reserve" / (s + ".json")) for s in sessions]
    require(len(sessions) == 66 and digest(raw) == CUES, "Changed primary annotations")
    cues = dict(zip(sessions, map(json.loads, raw), strict=True))
    for key, text in refs.items():
        row = cues[session(key)][key]
        require(row["transcript"] == text and 0 <= row["start"] < row["end"], "Original cue mismatch")
    require(digest(pixels[k] for k in sorted(pixels)) == PIXELS, "Changed development crops")
    checked_plan(PLAN, refs, pixels)
    return refs, pixels


def write_packet(root, plan, refs, pixels):
    """Pseudorandomize saved and query positions independently by crop bytes."""
    root.mkdir(mode=0o700)
    blind, sealed = root / "blind", root / "sealed"
    blind.mkdir(mode=0o700)
    sealed.mkdir(mode=0o700)

    def order(key):
        return sha256(pixels[key]).digest()

    def render(name, saved, queries):
        folder = blind / name
        folder.mkdir(mode=0o700)
        manifest = []
        for i, k in enumerate(saved + queries):
            enrolled = i < len(saved)
            manifest.append(dict(index=i, beams=[], enrollment=enrolled, phrase=refs[k] if enrolled else ""))
            (folder / f"{i}.gray").write_bytes(pixels[k])
        (folder / "repeat.json").write_bytes(encode(manifest))
        (folder / "SOURCE.txt").write_text(NOTICE)

    saved = sorted((a for a, _, _ in plan), key=order)
    queries, key = [], []
    for i, (a, b, kind) in enumerate(sorted(plan, key=lambda pair: order(pair[1]))):
        render(f"{i:02}", [a], [b])
        queries.append(b)
        key.append(dict(pair=i, counterpart=saved.index(a), kind=kind, reference=refs[b],
                        saved_id=a, query_id=b))
    render("saturated", saved, queries)
    (sealed / "key.json").write_bytes(encode(key))


def fingerprint(folder):
    names = sorted(folder.iterdir())
    return digest(p.name.encode() + b"\0" + read(p) for p in names)


def packets(root, saturated=False):
    """Arguments for native_memory.run(folder, 'Quick', n, count). No key access."""
    blind = root / "blind"
    count = len(PLAN)
    names = [f"{i:02}" for i in range(count)] + ["saturated"]
    require(not blind.is_symlink() and set(blind.iterdir()) == {blind / n for n in names},
            "Wrong packet layout")
    paths = [blind / n for n in names]
    require(all(d.is_dir() and not d.is_symlink() for d in paths)
            and digest(bytes.fromhex(fingerprint(d)) for d in paths) == BLIND, "Changed blind packet")
    return [(paths[-1], count, count)] if saturated else [(d, 1, 1) for d in paths[:-1]]


def verify(root):
    packets(root)
    raw = read(root / "sealed/key.json")
    require(sha256(raw).hexdigest() == KEY, "Changed scoring key")
    return json.loads(raw)


def score(root, records, saturated=False):
    """After all runs, score concatenated native results. Return counts only."""
    if __package__:
        from . import native_memory
    else:
        import native_memory
    key = verify(root)
    require(len(records) == len(key), "Missing query results")
    totals = {}
    for i, (answer, rec) in enumerate(zip(key, records, strict=True)):
        name = "saturated" if saturated else f"{i:02}"
        manifest = json.loads(read(root / "blind" / name / "repeat.json"))
        labels = [r["phrase"] for r in manifest if r["enrollment"]]
        n = len(labels)
        ix = answer["counterpart"] if saturated else 0
        require(answer["pair"] == i and rec["index"] == (n+i if saturated else 1)
                and len(rec["removing"]) == n and rec["beams"]
                and all(type(k) is int and -1 <= k < n for k in
                        [rec["nearest"], rec["automatic"], rec["manual"], rec["legacy"], *rec["removing"]]),
                "Incomplete or misindexed result")
        result = native_memory.score(labels, [answer["reference"]], [rec])
        require(result["repeats"] == 0, "A query is in the library")
        result.update(nearest_pair=int(rec["nearest"] == ix),
                      automatic_pair=int(rec["automatic"] == ix), manual_pair=int(rec["manual"] == ix))
        kind = answer["kind"]
        for group in {"all", kind, "longer" if kind == "longer" else "single"}:
            totals.setdefault(group, Counter()).update(result)
    return {k: dict(v) for k, v in sorted(totals.items())}


def prepare(public, dest):
    require(not dest.exists() and not dest.is_symlink(), "Use a new output folder")
    refs, pixels = public_data(public)
    dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with TemporaryDirectory(dir=dest.parent) as temp:
        folder = Path(temp) / "packet"
        write_packet(folder, PLAN, refs, pixels)
        verify(folder)
        folder.rename(dest)


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", required=True, action="store_true")
    parser.add_argument("action", choices=["prepare", "verify"])
    parser.add_argument("--public", type=Path, default=Path("/tmp/ls5k"))
    parser.add_argument("--output", type=Path, default=Path("/tmp/ls5k/change-pairs/packet"))
    args = parser.parse_args()
    if args.action == "prepare":
        prepare(args.public, args.output)
    answers = verify(args.output)
    print(json.dumps(dict(pairs=len(answers), categories=Counter(r["kind"] for r in answers),
                          blind_sha256=BLIND, scoring_sha256=KEY)))
