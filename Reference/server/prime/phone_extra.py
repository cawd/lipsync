"""Freeze a single-ID LipType diagnostic. Never fit, score or publish it here.

    python -B server/prime/phone_extra.py --public-data-only prepare WORK --benchmark LIPTYPE
    python -B server/prime/phone_extra.py --public-data-only verify WORK/phone-extra

Add --edge to prepare or verify the separate phone-extra-edge diagnostic.
The Mac prepare step needs the pinned 867-clip research benchmark, numpy and
Apple's Swift tools. Only the 24 new candidates go through Vision. A frozen
comparison must count every missing track as an empty prediction.
"""
import argparse
from collections import defaultdict
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import zipfile

if __package__:
    from . import open_memory, speaker_split
else:
    import open_memory
    import speaker_split

ROOT = Path(__file__).resolve().parents[2]
URL = "https://www.asarif.com/resources/LipType_Data.zip"
SIZE, DIRECTORY, README = 3164477708, 3163414465, 3163409819
RAW = "7cc2fecc4c787a37dd60d194299955e95a5dd4f78f99f05a95dffd17187f575b"
CROPPER = "4b4c8035db27499d0a2eea811c5a51f1bc8abb68924f38de911dc101d3f3f804"
CROPS = "e333a7474579c53566042cf0bb73d92baeb0fda11ed0f2df9e9c453ea75a4e4a"
SPLIT = "c3608c74ed4afc0b9b04c39360e75a7175c9e7980b1b347422bcc83d4a23e748"
EDGE_SOURCE = "3f475462409eb449250d346d837447f8fa05ca4aa66ea9ea216f2ad985df22be"
EDGE_CROPS = "8b64e9f6bae8e83bd0b30d29a4d7183f21270be70d451da5d857fb084f0b9b19"
EDGE_SPLIT = "7b9fd47aeaa74511fba2623d98f5fd3a4bd854c30653d589091ae445d0b4b84c"
CREDIT = f"""Laxmi Pandey and Ahmed Sabbir Arif, LipType (CHI 2021).
https://www.asarif.com/pub/Pandey_CHI2021_LipType.pdf
{URL}
Local research evaluation only. No training, distribution or model selection.
P7 only, repeated intended prompts, no independent per-take transcripts.
Filename Ph0..29 maps to README Ph1..30 in version 7 (LRS) or 10 (everyday).
Android front camera. Apple Vision video-only 88x88 grayscale at 25 Hz.
Count 13 tracking failures as empty predictions in the full 21-take result.
Keep separate from the earlier MediaPipe benchmark. No novel-text claim.
"""
EDGE_CREDIT = CREDIT.replace("Count 13 tracking failures", "Count 3 tracking failures") + """\
Exploratory recovery on the 13 failed native tracks only. Eight unchanged.
Ten additional tracks allow at most one eighth of the enclosing box below
the frame, with >=5 source pixels below every observed outer lip landmark.
Sample using the existing edge clamp. No gain in recognition established.
"""


def fingerprint(mapping):
    return sha256(json.dumps(mapping, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def folder_pin(folder):
    if folder.is_symlink() or not folder.is_dir():
        raise ValueError("Expected a local research directory")
    return fingerprint({p.name: open_memory.digest(p) for p in folder.iterdir()})


def interval(work, start, end):
    """Fetch exactly [start, end) from the official release. Cache only checked ranges."""
    path = work / ("part-" + str(start))
    length = end - start
    if not 0 < length <= SIZE - DIRECTORY or start < 0 or end > SIZE or path.is_symlink():
        raise ValueError("Invalid LipType interval")
    if not path.exists():
        span = f"{start}-{end-1}"
        data = subprocess.check_output([
            "/usr/bin/curl", "--disable", "--silent", "--show-error", "--fail",
            "--max-time", "60", "--max-filesize", str(length), "--range", span,
            "--write-out", "%{http_code} %header{content-range}", URL])
        if data[length:] != f"206 bytes {span}/{SIZE}".encode():
            raise ValueError("Unexpected LipType HTTP range or size")
        with path.open("xb") as f:
            f.write(data[:length])
    if not path.is_file() or path.stat().st_size != length:
        raise ValueError("Incomplete cached LipType interval")
    return path.read_bytes()


def candidates(rows, crc):
    """Group before filtering. A conflicting sibling poisons its whole nominal key."""
    groups, keys = defaultdict(list), defaultdict(list)
    for row in rows:
        key = row["speaker"], row["version"], row["phrase"]
        group = row["size"], crc[row["member"]]
        groups[group].append(row)
        keys[key].append(group)
    conflicts = set()
    for group, items in groups.items():
        labels = {(r["speaker"], r["version"], r["phrase"]) for r in items}
        if group[0] == 0 or len(labels) != 1:
            conflicts.update(labels)
    for key, members in sorted(keys.items()):
        if key[1] not in (7, 10) or key in conflicts or len(members) > 3:
            continue
        for group in set(members):
            if len(groups[group]) in (2, 3):
                yield sorted(groups[group], key=lambda r: r["member"])


def recover(work, prior):
    """Use a sparse temporary ZIP so zipfile checks names, lengths and CRCs."""
    sys.path.insert(0, str(ROOT))
    try:
        from scripts import liptype_eval
    finally:
        sys.path.pop(0)
    tail = interval(work, DIRECTORY, SIZE)
    if sha256(tail).hexdigest() != liptype_eval.INDEX_SHA:
        raise ValueError("LipType central directory changed")
    with tempfile.TemporaryFile(dir=work) as f:
        f.seek(DIRECTORY)
        f.write(tail)
        f.seek(README)
        f.write(interval(work, README, README + 4306))
        with zipfile.ZipFile(f) as z:
            entries = sorted(z.infolist(), key=lambda i: i.header_offset)
            ends = {a.filename: b.header_offset for a, b in zip(entries, entries[1:])}
            clips = [i for i in entries if i.filename.endswith(".mp4")]
            rows = liptype_eval.parse(clips, z.read("LipType Dataset/README.txt"))
            eligible = [r for r in rows if not r.get("rejected")]
            if {r["id"]: r["reference"] for r in eligible} != prior:
                raise ValueError("Prior benchmark no longer matches the release")
            labels = {(r["version"], r["phrase"]): r["reference"] for r in eligible}
            previous = {r["speaker"] for r in eligible}
            groups = list(candidates(rows, {i.filename: i.CRC for i in clips}))
            extra = [g for g in groups if g[0]["speaker"] not in previous]
            if (len(groups), len(extra), sum(map(len, extra))) != (71, 24, 56):
                raise ValueError("Unexpected recovery population")
            videos, refs = {}, {}
            for group in extra:
                copies = set()
                first = group[0]
                for n, row in enumerate(group):
                    info = z.getinfo(row["member"])
                    f.seek(info.header_offset)
                    f.write(interval(work, info.header_offset, ends[info.filename]))
                    data = z.read(info)
                    copies.add(sha256(data).hexdigest())
                    if n == 0:
                        videos[first["id"]] = data
                if len(copies) != 1:
                    raise ValueError("Duplicate filenames disagree on full content")
                refs[first["id"]] = labels[first["version"], first["phrase"]]
    hashes = {k: sha256(v).hexdigest() for k, v in videos.items()}
    if len(set(hashes.values())) != 24 or fingerprint(hashes) != RAW:
        raise ValueError("Changed or duplicate candidate video")
    return videos, refs


def crop(work, videos):
    sources = ("scripts/crop-evaluation.sh", "scripts/crop-evaluation.swift",
               "LipSyncApp/Capture/MouthCropper.swift", "LipSyncApp/Timeline/FrameTimeline.swift")
    if fingerprint({s: open_memory.digest(ROOT / s) for s in sources}) != CROPPER:
        raise ValueError("Mac cropper changed. Re-audit before creating another split.")
    crops = work / "crops"
    if not crops.exists():
        with tempfile.TemporaryDirectory(dir=work) as temp:
            for key, data in videos.items():
                (Path(temp) / (key + ".mp4")).write_bytes(data)
            # A tracking failure deliberately returns 1. Check every output below.
            result = subprocess.run(["nice", "-n", "15", "/bin/bash", ROOT / sources[0], temp, crops],
                                    env=dict(os.environ, TMPDIR=str(work)), stdout=subprocess.DEVNULL)
            if result.returncode not in (0, 1):
                raise RuntimeError("Vision extraction failed")
    if folder_pin(crops) != CROPS:
        raise ValueError("Vision output or tracking coverage changed")
    return crops


def edge_source():
    """Change one guard in a temporary copy. The existing sampler clamps edges."""
    source = (ROOT / "LipSyncApp/Capture/MouthCropper.swift").read_text()
    # Alignment.center uses top-left pixels. Vision contour points use bottom-left pixels.
    original = "center.x + radius < CGFloat(width - 1), center.y + radius < CGFloat(height - 1),"
    replacement = """center.x + radius < CGFloat(width - 1), center.y + 0.75 * radius < CGFloat(height - 1),
              current.contour.visionPoints.allSatisfy({ $0.y >= 5 }),"""
    source = source.replace(original, replacement)
    if sha256(source.encode()).hexdigest() != EDGE_SOURCE:
        raise ValueError("Changed temporary cropper")
    return source


def retry_edges(work, videos, baseline):
    """Retry only failed P7 tracks. The same video, timeline and 88-pixel sampler apply."""
    _, valid = cohort(baseline)
    retry = work / "edge-crops"
    source = edge_source()
    if not retry.exists():
        with tempfile.TemporaryDirectory(dir=work) as temp:
            scratch = Path(temp)
            clips = scratch / "failed"
            clips.mkdir()
            for key, data in videos.items():
                if key.startswith("liptype_p07_") and key not in valid:
                    (clips / (key + ".mp4")).write_bytes(data)
            (scratch / "Edge.swift").write_text(source)
            env = dict(os.environ, TMPDIR=temp)
            subprocess.run(["nice", "-n", "15", "xcrun", "swiftc", "-O", "-parse-as-library",
                            "-swift-version", "6", "-target", "arm64-apple-macos15.0",
                            ROOT / "scripts/crop-evaluation.swift", scratch / "Edge.swift",
                            ROOT / "LipSyncApp/Timeline/FrameTimeline.swift", "-o", scratch / "edge"],
                           check=True, env=env)
            result = subprocess.run(["nice", "-n", "15", scratch / "edge", clips, retry],
                                    stdout=subprocess.DEVNULL, env=env)
            if result.returncode not in (0, 1):
                raise RuntimeError("Vision retry failed")
    if folder_pin(retry) != EDGE_CROPS:
        raise ValueError("Unexpected edge retry output")
    return retry


def motion(data):
    """Remove stationary appearance and global brightness from a block-motion sketch."""
    import numpy as np
    frames = np.frombuffer(data, dtype=np.uint8).reshape(-1, 88, 88)
    samples = frames[np.linspace(0, len(frames)-1, 16).round().astype(int)]
    blocks = samples.reshape(16, 11, 8, 11, 8).mean(axis=(2, 4), dtype=np.float32)
    blocks -= blocks.mean(axis=0)
    blocks -= blocks.mean(axis=(1, 2), keepdims=True)
    return blocks


def similarity(probes, gallery):
    """Peak normalized correlation with optional flip and up to one bin of lag."""
    import numpy as np

    def norm(x):
        flat = x.reshape(len(x), -1)
        return flat / np.maximum(1e-6, np.linalg.norm(flat, axis=1, keepdims=True))

    result = np.full((len(probes), len(gallery)), -1., dtype=np.float32)
    for a, b in ((slice(None), slice(None)), (slice(1, None), slice(None, -1)),
                 (slice(None, -1), slice(1, None))):
        old = norm(gallery[:, b])
        for view in (probes, probes[:, :, :, ::-1]):
            result = np.maximum(result, norm(view[:, a]) @ old.T)
    return result


def screen(crops, benchmark, inventory, retry=None):
    import numpy as np
    seen = set()

    def read(path, expected=None):
        if path.is_symlink() or not path.is_file():
            raise ValueError("Invalid research crop")
        data = path.read_bytes()
        digest = sha256(data).hexdigest()
        if digest in seen or (expected and expected != digest):
            raise ValueError("Changed or duplicate decoded crop")
        seen.add(digest)
        return motion(data)

    old = np.stack([read(benchmark / (k + ".gray"), r["sha256"]) for k, r in inventory.items()])
    paths = sorted(crops.glob("*.gray"))
    if retry is not None:
        paths.extend(sorted(retry.glob("*.gray")))
    new = np.stack([read(p) for p in paths])
    cross, within = similarity(new, old), similarity(new, new)
    np.fill_diagonal(within, -1)
    if new.std(axis=(1, 2, 3)).min() < .5 or max(cross.max(), within.max()) >= .85:
        raise ValueError("Low motion or possible near duplicate. Quarantine for review.")
    return dict(previous=float(cross.max()), candidates=float(within.max()))


def cohort(folder, *, edge=False):
    """Require the frozen manifest, all tracked crops and every tracking failure."""
    if folder_pin(folder) != (EDGE_SPLIT if edge else SPLIT):
        raise ValueError("Changed phone diagnostic. Preserve the full denominator.")
    refs = {r["id"]: r["reference"] for r in json.loads((folder / "manifest.json").read_bytes())}
    valid = {r["id"] for r in json.loads((folder / "valid.json").read_bytes())}
    return refs, valid


def freeze(work, refs, crops, retry=None):
    # P6 has cross-version conflicts and all three recordings last under one second.
    # Do not replace failing P7 tracks with successful tracks from the excluded ID.
    rows = [dict(id=k, reference=v) for k, v in sorted(refs.items()) if k.startswith("liptype_p07_")]
    files = {p.stem: p for p in crops.glob("*.gray")}
    edge = retry is not None
    if edge:
        extra = {p.stem: p for p in retry.glob("*.gray")}
        if files.keys() & extra.keys() or len(extra) != 10:
            raise ValueError("Retry must add ten tracks without replacing any baseline track")
        files.update(extra)
    valid = [r for r in rows if r["id"] in files]
    if (len(rows) != 21 or len(valid) != (18 if edge else 8)
            or len({speaker_split.normalized(r["reference"]) for r in rows}) != 21):
        raise ValueError("Incomplete or repeated P7 cohort")
    folder = work / ("phone-extra-edge" if edge else "phone-extra")
    folder.mkdir(mode=0o700)
    for row in valid:
        source = files[row["id"]]
        (folder / source.name).write_bytes(source.read_bytes())
    (folder / "manifest.json").write_text(json.dumps(rows))
    (folder / "valid.json").write_text(json.dumps(valid))
    (folder / "SOURCE.txt").write_text(EDGE_CREDIT if edge else CREDIT)
    cohort(folder, edge=edge)
    if edge:
        return folder
    with tarfile.open(work / "phone-extra.tar", "x") as archive:
        for p in sorted(folder.iterdir()):
            speaker_split.write(archive, folder.name + "/" + p.name, p.read_bytes())
    return folder


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", required=True, action="store_true")
    parser.add_argument("action", choices=("prepare", "verify"))
    parser.add_argument("folder", type=Path)
    parser.add_argument("--benchmark", type=Path)
    parser.add_argument("--edge", action="store_true", help="Separate exploratory bottom-edge retry")
    args = parser.parse_args()
    folder = args.folder.absolute()
    summary = {}
    if args.action == "prepare":
        if not args.benchmark:
            parser.error("prepare requires --benchmark")
        prior, inventory, _ = open_memory.phone(args.benchmark, "test")
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        videos, refs = recover(folder, prior)
        crops = crop(folder, videos)
        baseline = folder / "phone-extra"
        if not baseline.exists():
            summary["maximum_correlation"] = screen(crops, args.benchmark, inventory)
            freeze(folder, refs, crops)
        if args.edge:
            retry = retry_edges(folder, videos, baseline)
            summary["maximum_correlation"] = screen(crops, args.benchmark, inventory, retry)
            if not (folder / "phone-extra-edge").exists():
                freeze(folder, refs, crops, retry)
            folder = folder / "phone-extra-edge"
        else:
            folder = baseline
    refs, valid = cohort(folder, edge=args.edge)
    print(json.dumps(dict(**summary, total=len(refs), tracked=len(valid), sha256=EDGE_SPLIT if args.edge else SPLIT)))


if __name__ == "__main__":
    main()
