"""Audit the research release of MELDER before any visual-only evaluation.

    python scripts/melder_eval.py /work/melder --zip /work/melder.zip --audit-only --verify-content

The default audit reads only the pinned ZIP directory. --verify-content also
reads local members to confirm their checksums. Neither needs packages.
For extraction only, supply --verified instead of --audit-only with an
independent mapping JSON {"source": "...", "prompts": {"melder_stationary_p02_01": 1}}.
Prompt numbers index Appendix A. Never derive a mapping from the VSR model.

    pip install --no-deps mediapipe==0.10.33
    pip install "numpy<2" opencv-python-headless==4.11.0.86 absl-py flatbuffers matplotlib pypdf==7.4.2 av==16.1.0

The source ZIP lacks an authoritative clip-to-prompt mapping. Appendix A is a
prompt bank, not proof of file ordering. Reject every conflicting or missing
recording. Only separate, independently verified labels may enter a manifest.
"""
import argparse
from collections import Counter
import hashlib
import io
import json
import os
from pathlib import Path
import re
from urllib.request import Request, urlopen
import zipfile

DATA = "https://www.theiilab.com/resources/MELDER_Data.zip"
PAPER = "https://theiilab.com/pub/Pandey_CHI2024_MELDER.pdf"
SIZE = 2861983176
# Directory and end record, excluding the tail of the final media file.
INDEX_SHA = "6e361c0ae3ece8a6a03e03ea7b0f785f46f8d3874ef85255057ab1f2be090432"
CONDITIONS = {"Stationary": "stationary", "Mobile": "walking"}
SOURCE = f"""Pandey & Arif, MELDER, CHI 2024. Research evaluation only.
{PAPER}
{DATA}
Experiments 3 and 4 recorded silent mouthing on participant smartphones.
Stationary and walking participant IDs are independent. The archive includes
empty files and identical videos with different nominal phrase IDs. No label
is inferred from the filename or recognition output.
"""


def fetch(url, size, *, start=None):
    headers = {"User-Agent": "LipSync-MELDER-research/1.0"}
    if start is not None:
        headers["Range"] = f"bytes={start}-{start + size - 1}"
    with urlopen(Request(url, headers=headers), timeout=90) as response:
        if start is not None and (response.status != 206 or response.headers.get("Content-Range") !=
                                  f"bytes {start}-{start + size - 1}/{SIZE}"):
            raise ValueError("Server did not return the requested ZIP interval")
        payload = response.read(size + 1)
        if len(payload) != size:
            raise ValueError("Unexpected source size")
        return payload


def index(archive):
    if archive:
        with archive.open("rb") as f:
            if f.seek(0, 2) != SIZE:
                raise ValueError("Unexpected MELDER archive length")
            f.seek(-65536, 2)
            tail = f.read()
    else:
        tail = fetch(DATA, 65536, start=SIZE-65536)
    if hashlib.sha256(tail[-63369:]).hexdigest() != INDEX_SHA:
        raise ValueError("MELDER central directory changed. Re-audit before using.")
    with zipfile.ZipFile(io.BytesIO(tail)) as z:
        clips = [i for i in z.infolist() if not i.is_dir()]
    counts = Counter((i.file_size, i.CRC) for i in clips)
    rows = []
    for info in clips:
        match = re.fullmatch(r"(Stationary|Mobile)_Condition/P(\d+)/P\2_?(\d+)(_vid)?\.(?i:mov|mp4)", info.filename)
        if not match:
            raise ValueError(f"Unknown member {info.filename}")
        condition, person, take, extra = match.groups()
        condition = CONDITIONS[condition]
        rejected = None
        if info.file_size == 0:
            rejected = "empty"
        elif counts[info.file_size, info.CRC] > 1:
            rejected = "conflicting_duplicate"
        elif extra or int(take) not in range(1, 31):
            rejected = "extra"
        rows.append(dict(id=f"melder_{condition}_p{int(person):02}_{int(take):02}{extra or ''}",
                         condition=condition, speaker=int(person), number=int(take), member=info.filename,
                         size=info.file_size, crc32=f"{info.CRC:08x}", rejected=rejected))
    if len(rows) != 783 or len({r["id"] for r in rows}) != len(rows):
        raise ValueError("Unexpected MELDER inventory")
    return sorted(rows, key=lambda r: r["id"])


def check_content(rows, archive):
    digests = {}
    with zipfile.ZipFile(archive) as z:
        for row in rows:
            if not row["size"]:
                continue
            digest = hashlib.sha256()
            with z.open(row["member"]) as f:
                while chunk := f.read(1 << 20):
                    digest.update(chunk)
            value = digest.hexdigest()
            if digests.setdefault((row["crc32"], row["size"]), value) != value:
                raise ValueError("CRC collision, review files independently")
            row["sha256"] = value
    return len(set(digests.values()))


def audit(root, archive, verify=False):
    rows = index(archive)
    summary = {"distinct_nonempty_sha256": check_content(rows, archive)} if verify else {}
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    for condition in CONDITIONS.values():
        group = [r for r in rows if r["condition"] == condition]
        dest = root / condition
        dest.mkdir(mode=0o700, exist_ok=True)
        (dest / "inventory.json").write_text(json.dumps(group, indent=2))
        (dest / "SOURCE.txt").write_text(SOURCE)
        summary[condition] = dict(files=len(group), **Counter(r["rejected"] or "unverified" for r in group))
    (root / "audit.json").write_text(json.dumps(summary, indent=2))
    print(json.dumps(summary), flush=True)
    return rows


TASK = "https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task"
TASK_SHA = "64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff"
PAPER_SHA = "00a5ef014d5ecbccd39e179e837e0d83a76b69aa60efb92adeac2910f88bf968"


def pinned(path, url, count, digest):
    raw = path.read_bytes() if path else fetch(url, count)
    if hashlib.sha256(raw).hexdigest() != digest:
        raise ValueError(f"Unexpected source digest for {url}")
    return raw


def references(paper):
    from pypdf import PdfReader
    doc = PdfReader(io.BytesIO(pinned(paper, PAPER, 34186998, PAPER_SHA)))
    appendix = doc.pages[-1].extract_text().split("A EXPERIMENTAL DATASET")[-1]
    phrases = re.findall(r"^\((\d+)\) ([a-z ]+)$", appendix, re.M)
    if [int(n) for n, _ in phrases] != list(range(1, 31)):
        raise ValueError("Unexpected Appendix A numbering")
    texts = [t for _, t in phrases]
    if hashlib.sha256("\n".join(texts).encode()).hexdigest() != "a8237eacab7b5eed7f7c0211586f9d6640480200c2160863a357a8e8edf1a752":
        raise ValueError("Appendix A extraction changed")
    return texts


def crop(payload, detector):
    """Mirror the app's eye scale and two-frame smoothing, using MediaPipe."""
    import av
    import cv2
    import mediapipe as mp
    import numpy as np
    frames, times = [], []
    previous = None
    with av.open(io.BytesIO(payload), format="mov") as container:
        stream = container.streams.video[0]
        stream.codec_context.thread_count = 1
        for image in container.decode(stream):
            if image.time is None or (times and image.time <= times[-1]) or image.rotation % 90:
                raise ValueError("Invalid frame metadata")
            if times and image.time - times[0] > 15:
                raise ValueError("Exceeds the 15 second limit")
            rgb = np.ascontiguousarray(np.rot90(image.to_ndarray(format="rgb24"), image.rotation // 90))
            height, width = rgb.shape[:2]
            resized = cv2.resize(rgb, (round(width * 512 / height), 512), interpolation=cv2.INTER_AREA)
            result = detector.detect(mp.Image(image_format=mp.ImageFormat.SRGB, data=resized))
            frames.append(None)
            times.append(image.time)
            if not result.face_landmarks:
                continue
            pts = np.array([(p.x*width, p.y*height) for p in result.face_landmarks[0]])
            left = pts[[33, 133, 159, 145]].mean(axis=0)
            right = pts[[362, 263, 386, 374]].mean(axis=0)
            x, y = pts[[61, 185, 40, 39, 37, 0, 267, 269, 270, 409, 291,
                        375, 321, 405, 314, 17, 84, 181, 91, 146]].mean(axis=0)
            if right[0] - left[0] < 32:
                continue
            current = (right-left)/54.3
            dx, dy = current if previous is None else (current + previous)/2
            if min(x, y, width-1-x, height-1-y) < 43.5*(abs(dx)+abs(dy)):
                continue
            previous = current
            matrix = np.array([[dx, -dy, x-43.5*(dx-dy)], [dy, dx, y-43.5*(dx+dy)]])
            patch = cv2.warpAffine(rgb, matrix, (88, 88), flags=cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP)
            frames[-1] = cv2.cvtColor(patch, cv2.COLOR_RGB2GRAY).tobytes()
    valid = [i for i, f in enumerate(frames) if f is not None]
    if len(valid) < 5:
        raise ValueError("Insufficient tracking")
    ticks = np.array(times)[valid]
    if max(np.diff(ticks)) > 0.2:
        raise ValueError("Tracking gap")
    targets = np.arange(ticks[0], ticks[-1]+0.00001, .04)
    if not 5 <= len(targets) <= 375:
        raise ValueError("Invalid resampled duration")
    return b"".join(frames[valid[i]] for i in np.abs(targets[:, None]-ticks).argmin(axis=1))


def detector(task):
    import mediapipe as mp
    from mediapipe.tasks.python import vision
    options = vision.FaceLandmarkerOptions(base_options=mp.tasks.BaseOptions(model_asset_buffer=task))
    return vision.FaceLandmarker.create_from_options(options)


def extract(rows, args):
    import av
    selected = json.loads(args.verified.read_text())
    mapping = selected["prompts"]
    if not selected["source"].strip() or not mapping or not isinstance(mapping, dict):
        raise ValueError("Missing independent verification")
    usable = {r["id"]: r for r in rows if not r["rejected"]}
    if not mapping.keys() <= usable.keys() or any(type(i) is not int or not 1 <= i <= 30 for i in mapping.values()):
        raise ValueError("Mapping contains an invalid prompt or excluded recording")
    bank = references(args.paper)
    task = pinned(args.task, TASK, 3758596, TASK_SHA)
    with zipfile.ZipFile(args.zip) as archive, detector(task) as model:
        for condition in CONDITIONS.values():
            entries = [key for key in sorted(mapping) if usable[key]["condition"] == condition]
            if not entries:
                continue
            dest = args.root / condition / "verified"
            dest.mkdir(mode=0o700)
            manifest, failures = [], []
            for key in entries:
                data = archive.read(usable[key]["member"])
                try:
                    (dest / (key + ".gray")).write_bytes(crop(data, model))
                except (ValueError, av.error.FFmpegError) as exc:
                    failures.append(dict(id=key, error=str(exc)))
                # A failure still belongs in the denominator for end-to-end evaluation.
                manifest.append(dict(id=key, reference=bank[mapping[key]-1]))
            (dest / "manifest.json").write_text(json.dumps(manifest))
            (dest / "failures.json").write_text(json.dumps(failures))
            (dest / "SOURCE.txt").write_text(SOURCE + "Mapping source: " + selected["source"] + "\n")
            print(f"{condition} {len(manifest)} references, {len(failures)} failed clips")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--zip", type=Path, help="Use an existing complete archive")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--audit-only", action="store_true")
    group.add_argument("--verified", type=Path, help="Independent clip-to-Appendix A mapping")
    parser.add_argument("--verify-content", action="store_true", help="Hash all nonempty local videos")
    parser.add_argument("--task", type=Path, help="Local MediaPipe Face Landmarker v1 for offline extraction")
    parser.add_argument("--paper", type=Path, help="Local paper PDF for offline extraction")
    args = parser.parse_args()
    if (args.verified or args.verify_content) and not args.zip:
        parser.error("--zip is required for local content verification or extraction")
    os.umask(0o077)
    rows = audit(args.root, args.zip, args.verify_content)
    if args.verified:
        extract(rows, args)


if __name__ == "__main__":
    main()
