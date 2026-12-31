"""Build a separate public TaL training-pair directory on the GPU worker.

From /work, run python -B -u scripts/tal_pairs.py. Reuses silent/, cache/,
train/, dev/, test/, exclude.json and the Auto-AVSR tokenizer. Only TaL1
needs shared voiced prompts. Silent training rows always keep their own IDs.
"""
import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import subprocess

if __package__:
    from . import tal_auxiliary as aux
else:
    import tal_auxiliary as aux


def canonical(root):
    silent = root / "silent"
    exclude = root / "exclude.json"
    users, _, seen = aux.restrictions(silent, [exclude])
    blocked = {aux.normalized(r["reference"]) for r in json.loads(exclude.read_bytes())}
    if len(blocked) != 1922:
        raise ValueError("Incomplete SoniSpeech exclusions")
    inventory = {r["id"]: r for r in json.loads((silent / "inventory.json").read_bytes())}
    rows = [dict(**r, sha256=inventory[r["id"]]["sha256"]) for r in json.loads((silent / "manifest.json").read_bytes())]
    # Re-derive from the pinned full inventory, including pilot exclusions.
    groups = aux.partitions(rows)
    for name, group in groups.items():
        manifest = json.loads((root / name / "manifest.json").read_bytes())
        expected = {r["id"]:r["reference"] for r in group}
        if len(manifest) != len(expected) or {r["id"]:r["reference"] for r in manifest} != expected:
            raise ValueError("Noncanonical TaL split")
        if name != "train":
            blocked.update(map(aux.normalized, expected.values()))
    train = groups["train"]
    if len(train) != 555 or any(aux.normalized(r["reference"]) in blocked for r in train):
        raise ValueError("Training reference overlap")
    for r in train:
        path = root / "train" / (r["id"] + ".gray")
        if path.is_symlink() or sha256(path.read_bytes()).hexdigest() != r["sha256"]:
            raise ValueError("Silent training video mismatch")
        r["frames"] = inventory[r["id"]]["frames"]
    for directory in ("auxiliary", "soni"):
        path = root / directory / "inventory.json"
        if path.exists():
            seen.update(r["sha256"] for r in json.loads(path.read_bytes()) if "sha256" in r)
    return users, train, seen


def metadata(cache, users, offline):
    for dataset, sessions in aux.folders(users).items():
        dest = cache / dataset
        expected = {"aud": 8859} if dataset == "TaL80" else {"aud":1198, "xaud":48}
        for kind, count in expected.items():
            def count_files():
                return sum(1 for s in sessions for p in (dest/s).glob(f"*_{kind}.txt") if p.stat().st_size)
            if count_files() != count and not offline:
                dest.mkdir(parents=True, exist_ok=True)
                subprocess.run(["rsync", "-rt", "--timeout=180", "--chmod=Du+rwx,Fu+rw",
                                *["--include=/" + s + "/" for s in sessions],
                                f"--include=*_{kind}.txt", "--exclude=*",
                                aux.SOURCE + dataset + "/core/", str(dest) + "/"], check=True)
            if count_files() != count:
                raise ValueError(f"Incomplete {dataset} {kind} prompt cache")


def match(cache, users, rows):
    index = defaultdict(list)
    for dataset, sessions in aux.folders(users).items():
        for session in sessions:
            folder = cache / dataset / session
            if folder.is_symlink() or folder.parent.is_symlink():
                raise ValueError("Linked source folder")
            for path in sorted(folder.glob("*aud.txt")):
                if not re.fullmatch(r"[0-9]+_(?:x?aud)\.txt", path.name):
                    continue
                if dataset == "TaL80" and path.stem.endswith("_xaud"):
                    continue
                if path.is_symlink():
                    raise ValueError("Linked source metadata")
                text = path.read_text(encoding="utf-8-sig").splitlines()[0].strip()
                index[dataset, session, aux.normalized(text)].append((text, path.with_suffix(".mp4")))
    used, pairs, skipped = set(), [], []
    for row in rows:
        key = row["id"]
        if aux.speaker(key) not in users:
            raise ValueError("Excluded speaker")
        dataset, session = key.rsplit("_", 2)[0].split("_", 1)
        choices = index[dataset, session, aux.normalized(row["reference"])]
        if not choices:
            skipped.append(dict(id=key, excluded="No same-session prompt"))
            continue
        if len(choices) != 1 or choices[0][1] in used:
            raise ValueError("Ambiguous or repeated voiced recording")
        label, path = choices[0]
        if path.is_symlink():
            raise ValueError("Linked source video")
        used.add(path)
        pairs.append((row, label, path))
    return pairs, skipped


def tokenizer(root):
    # Match avsr.Recognizer.labels without loading the visual reader.
    import sentencepiece
    spm = Path(os.environ.get("AUTO_AVSR_ROOT", root / "vendor/auto_avsr")) / "spm/unigram"
    proc = sentencepiece.SentencePieceProcessor(model_file=str(spm / "unigram5000.model"))
    units = (spm / "unigram5000_units.txt").read_text().splitlines()
    ids = {line.split()[0]: i for i, line in enumerate(units, 1)}

    def encode(text):
        clean = " ".join(re.findall(r"[A-Z0-9']+", text.upper()))
        return [ids.get(piece, ids["<unk>"]) for piece in proc.encode(clean, out_type=str)]
    return encode


def verify(row, spoken, pixels, encode, seen):
    labels = encode(row["reference"])
    if not labels or labels != encode(spoken):
        return "Token mismatch"
    frames, remainder = divmod(len(pixels), 88*88)
    if remainder or not 5 <= frames <= 375:
        return "Invalid voiced duration"
    if len(labels) + sum(a == b for a,b in zip(labels, labels[1:])) > min(frames, row["frames"]):
        return "Impossible CTC alignment"
    digest = sha256(pixels).hexdigest()
    if digest in seen:
        return "Duplicate pixels"
    seen.add(digest)
    return None


def build(root, output, workers, offline):
    from tal_scale import CREDIT, encode
    if output.exists():
        raise FileExistsError(output)
    cache = root / "cache"
    users, rows, seen = canonical(root)
    tokens = tokenizer(root)
    metadata(cache, users, offline)
    pairs, audit = match(cache, users, rows)
    print("Matched", len(pairs), "of", len(rows), "silent rows", flush=True)
    if len(pairs) != 554:
        raise ValueError("Unexpected number of same-session voiced matches")
    if not offline:
        aux.sync(cache, users, [p for _, _, p in pairs])
    output.mkdir(mode=0o700)
    accepted = []
    with ThreadPoolExecutor(workers) as pool:
        for i in range(0, len(pairs), 2*workers):
            batch = pairs[i:i+2*workers]
            results = pool.map(encode, [p for _, _, p in batch])
            for (row, original, path), (text, pixels, issue) in zip(batch, results, strict=True):
                key = row["id"]
                item = dict(id=key, source=str(path.relative_to(cache)), mode="voiced",
                            silent_sha256=row["sha256"], silent_frames=row["frames"])
                audit.append(item)
                if not issue and text != original:
                    raise ValueError("Prompt changed during transfer")
                issue = issue or verify(row, text, pixels, tokens, seen)
                if issue:
                    item["excluded"] = issue
                    continue
                item.update(sha256=sha256(pixels).hexdigest(), frames=len(pixels)//7744)
                (output / (key + ".gray")).write_bytes(pixels)
                accepted.append(dict(id=key, reference=row["reference"]))
            if i % (workers*20) == 0:
                print("Decoded", i+len(batch), "accepted", len(accepted), flush=True)
    summary = dict(train=len(rows), matched=len(pairs), accepted=len(accepted),
                   speakers=len({aux.speaker(r["id"]) for r in accepted}),
                   exclusions=Counter(r["excluded"] for r in audit if "excluded" in r))
    print(json.dumps(summary), flush=True)
    (output / "inventory.json").write_text(json.dumps(audit))
    (output / "summary.json").write_text(json.dumps(summary))
    (output / "SOURCE.txt").write_text(CREDIT.split("Derived only")[0] + aux.SOURCE +
        "\nTaL voiced core lip videos matched to silent training prompts within each session. "
        "Nearest timestamp 25 Hz, grayscale 88x66 with 11 replicated rows above and below. "
        "TaL1 day 1 is video only. No audio or ultrasound. Training pairs only.\n")
    if not accepted:
        raise ValueError("No usable pairs")
    temp = output / "manifest.tmp"
    temp.write_text(json.dumps(accepted))
    temp.replace(output / "manifest.json")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--output", type=Path, default=Path("pairs"))
    parser.add_argument("--workers", type=int, default=4, choices=range(1, 17))
    parser.add_argument("--offline", action="store_true")
    args = parser.parse_args()
    build(args.root, args.output, args.workers, args.offline)
