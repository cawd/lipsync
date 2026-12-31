"""Build paired FLARE inputs from the previously scored public SoniSpeech sessions 002 and 003.

    python -B scripts/dual_crops.py --public-data-only prepare WORK --prior SONI_650
    python -B scripts/dual_crops.py --public-data-only verify WORK/duo

Preparation needs Apple Silicon, Swift 6 and the original soni_scale.py mouth
archive. Verification is standard-library only, including on a Linux worker.
No recognition, training, audio extraction, personal clips or held sessions.
"""
import argparse
from hashlib import file_digest, sha256
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SESSIONS = (2, 3)
TOTAL_BYTES = {2: 8551503948, 3: 8551278490}
IDS = tuple(f"test_{i:05d}" for i in range(50, 150))
PRIOR = "03674d06d60688612ed68fd9f448b9786694be48b89fcb82a80d62843442942c"
TIMELINE = "4b17edb80610c14e90c1fc9f6782092d3670ecef311754f323b85c1f2322ce64"
FACES = "be0718f7b7204305c7a8d3cf378f8727033c7713c039df714a82f9b077590e62"
COHORT = "b72cb85c67143add8d47f9610c1c1ad1ea1b64fdac8d0a7412dbf570c8d0a665"
CREDIT = """Ruidong Zhang, Jiacheng Liu, François Guimbretière, Cheng Zhang (2026).
Data from SoniSpeech: A Large-Scale Open-Vocabulary Tri-Modal Dataset for
Wearable Silent Speech Interfaces. Cornell University Library eCommons.
https://doi.org/10.7298/xjjr-9m85
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
Noncommercial research. One speaker, silent eval sessions 002 and 003.
Development only. All 100 intended utterances were previously evaluated.
No audio. Original transcript intervals and native 25 Hz timeline.
.gray is the archived Vision eye-aligned, mouth-centered grayscale 88x88 crop.
.face is a co-timed 88x88 center crop from a virtual 96x96 1.6x face square.
Vision face boxes sampled at 5 Hz and endpoints, interpolated and smoothed
over nine frames. Video pixels come from each selected frame, never interpolated
across time. Missing pairs count as empty predictions. No endpoint trimming.
"""


def read(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("Expected a regular public research file")
    return path.read_bytes()


def session(work, number):
    """Fetch just the exact pinned video + adjacent JSON range, ending before audio."""
    if number not in SESSIONS:
        raise ValueError("Only previously scored silent sessions 002 and 003 are eligible")
    if __package__:
        from . import soni_scale
    else:
        import soni_scale
    uid, offset, video_size, size, digest = soni_scale.SESSIONS[number]
    length = video_size + 108 + size
    span = f"{offset}-{offset + length - 1}"
    cached = work / f"{number}.bin"
    if not cached.exists():
        url = f"https://ecommons.cornell.edu/server/api/core/bitstreams/{uid}/content"
        with tempfile.NamedTemporaryFile(dir=work) as temp:
            response = subprocess.check_output([
                "/usr/bin/curl", "--disable", "--fail", "--silent", "--show-error",
                "--location", "--proto-redir", "=https", "--max-time", "180",
                "--max-filesize", str(length), "--range", span, "--output", temp.name,
                "--write-out", "%{http_code} %header{content-range}", url])
            if response != f"206 bytes {span}/{TOTAL_BYTES[number]}".encode():
                raise ValueError("Cornell returned a different range")
            payload = temp.read()
    else:
        payload = read(cached)
    if len(payload) != length or sha256(payload).hexdigest() != digest:
        raise ValueError("Cornell session checksum changed")
    filename = f"SoniSpeech_silent_eval/session_{number:03d}/transcript.json".encode()
    if payload[video_size+30:video_size+80] != filename:
        raise ValueError("Unexpected Cornell session")
    return memoryview(payload)[:video_size], json.loads(payload[-size:])


def previous(prior):
    rows = json.loads(read(prior / "manifest.json"))
    metrics = list(map(json.loads, read(prior / "metrics.jsonl").splitlines()))
    refs = {r["id"]: r["reference"] for r in rows if r["id"] in IDS}
    stats = {r["id"]: r for r in metrics if r["id"] in IDS}
    if len(rows) != 650 or len(metrics) != 650 or set(refs) != set(IDS) or stats.keys() != refs.keys():
        raise ValueError("Expected the original 650-clip public benchmark")
    h = sha256()
    lengths = {}
    for k in IDS:
        data = read(prior / (k + ".gray"))
        frames = stats[k]["output_frames"]
        if (len(data) != 7744 * frames or not 5 <= frames <= 375
                or frames != stats[k]["sampled_frames"] or frames != stats[k]["tracked_frames"]):
            raise ValueError("Archived mouth timeline has gaps")
        lengths[k] = frames
        h.update(sha256(data).digest() + sha256(refs[k].encode()).digest())
    if h.hexdigest() != PRIOR:
        raise ValueError("Mouth frames or development references changed")
    return refs, lengths


def cues(number, labels, refs, lengths):
    if number not in SESSIONS or list(labels) != list(IDS[(number-2)*50:(number-1)*50]):
        raise ValueError("Unexpected timed development IDs")
    result = []
    for k, r in labels.items():
        a, b = r["start"], r["end"]
        if (r["transcript"] != refs[k] or not 0 <= a < b or not .2 <= b-a <= 15
                or (result and a < result[-1]["end"] - .001)):
            raise ValueError("Inconsistent text or timing")
        result.append(dict(id=k, start=a, end=b, frames=lengths[k]))
    return result


def extract(work, refs, lengths):
    swift = Path(__file__).with_suffix(".swift")
    timeline = ROOT / "LipSyncApp/Timeline/FrameTimeline.swift"
    if sha256(read(swift)).hexdigest() != FACES or sha256(read(timeline)).hexdigest() != TIMELINE:
        raise ValueError("Extractor or original timeline changed")
    faces = work / "faces"
    faces.mkdir(exist_ok=True)
    records = []
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        tool = Path(tmp) / "dual"
        for n in SESSIONS:
            video, labels = session(work, n)
            metadata = cues(n, labels, refs, lengths)
            log = work / f"{n}.stats"
            if not log.exists():
                if not tool.exists():
                    subprocess.run(["nice", "-n", "15", "xcrun", "swiftc", "-O", "-parse-as-library",
                                    "-swift-version", "6", "-target", "arm64-apple-macos15.0",
                                    swift, timeline, "-o", tool], check=True, env=dict(os.environ, TMPDIR=tmp))
                mp4, timing = Path(tmp) / "video.mp4", Path(tmp) / "cues.json"
                mp4.write_bytes(video)
                timing.write_text(json.dumps(metadata))
                report = subprocess.check_output(["nice", "-n", "15", tool, mp4, timing, faces])
                log.write_bytes(report)
                mp4.unlink()
            records.extend(map(json.loads, read(log).splitlines()))
    if [r["id"] for r in records] != list(IDS) or any(r["frames"] != lengths[r["id"]] for r in records):
        raise ValueError("Incomplete or mismatched sample timeline")
    expected = {r["id"] + ".face" for r in records if not r["missing"]}
    if expected != {p.name for p in faces.iterdir()}:
        raise ValueError("Incomplete face inventory")
    return records


def verify(folder, expected):
    rows = json.loads(read(folder / "manifest.json"))
    if [r["id"] for r in rows] != list(IDS) or read(folder / "SOURCE.txt") != CREDIT.encode():
        raise ValueError("Development IDs, ordering or credits changed")
    names = {"manifest.json", "SOURCE.txt"}
    h = sha256()
    seen, references = set(), set()
    words = frames = missing = 0
    for r in rows:
        k, ref = r["id"], r["reference"]
        tokens = re.findall(r"\w+", ref.casefold())
        normalized = "".join(tokens).replace("_", "")
        if not normalized or normalized in references:
            raise ValueError("Invalid development reference")
        references.add(normalized)
        words += len(tokens)
        if set(r) == {"id", "reference", "missing"} and r["missing"] is True:
            missing += 1
            mouth = face = b""
        elif set(r) == {"id", "reference"}:
            mouth, face = (read(folder / (k + suffix)) for suffix in (".gray", ".face"))
            if len(mouth) != len(face) or len(face) % 7744 or not 5 <= len(face)//7744 <= 375:
                raise ValueError("Unpaired mouth and face timeline")
            frames += len(face)//7744
            names.update((k + ".gray", k + ".face"))
            for data in (mouth, face):
                digest = sha256(data).digest()
                if digest in seen:
                    raise ValueError("Duplicate video stream")
                seen.add(digest)
        else:
            raise ValueError("Unexpected manifest fields")
        h.update(sha256(mouth).digest() + sha256(face).digest() + sha256(ref.encode()).digest())
    if {p.name for p in folder.iterdir()} != names:
        raise ValueError("Unexpected public files")
    if words != 1478 or h.hexdigest() != expected:
        raise ValueError("Paired study digest changed")
    return dict(clips=len(rows), words=words, frames=frames, missing=missing, sha256=h.hexdigest())


def prepare(work, prior):
    work.mkdir(mode=0o700, parents=True, exist_ok=True)
    refs, lengths = previous(prior)
    reports = extract(work, refs, lengths)
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        folder = Path(tmp) / "duo"
        folder.mkdir(mode=0o700)
        rows = []
        for r in reports:
            k = r["id"]
            row = dict(id=k, reference=refs[k])
            if r["missing"]:
                row["missing"] = True
            else:
                for source, suffix in ((prior, ".gray"), (work / "faces", ".face")):
                    name = k + suffix
                    (folder / name).write_bytes(read(source / name))
            rows.append(row)
        (folder / "manifest.json").write_text(json.dumps(rows, ensure_ascii=False), encoding="utf-8")
        (folder / "SOURCE.txt").write_text(CREDIT, encoding="utf-8")
        result = verify(folder, COHORT)
        archive = Path(tmp) / "duo.tar"
        with tarfile.open(archive, "x") as tar:
            for p in sorted(folder.iterdir()):
                data = read(p)
                info = tarfile.TarInfo("duo/" + p.name)
                info.size, info.mode = len(data), 0o600
                tar.addfile(info, io.BytesIO(data))
        if (work / "duo").exists() or (work / "duo.tar").exists():
            raise FileExistsError("Use a fresh work directory")
        folder.rename(work / "duo")
        archive.rename(work / "duo.tar")
        with (work / "duo.tar").open("rb") as stream:
            result["archive"] = file_digest(stream, "sha256").hexdigest()
    return result


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", required=True, action="store_true")
    parser.add_argument("action", choices=("prepare", "verify"))
    parser.add_argument("folder", type=Path)
    parser.add_argument("--prior", type=Path)
    args = parser.parse_args()
    if args.action == "prepare":
        if not args.prior:
            parser.error("prepare needs --prior")
        result = prepare(args.folder.absolute(), args.prior)
    else:
        result = verify(args.folder, COHORT)
    print(json.dumps(result))


if __name__ == "__main__":
    main()
