"""Add synchronized full-face crops to frozen public SoniSpeech mouths.

Local metadata-only step from the repository root:
    python -B server/prime/conversation_face.py --public-data-only plan --plan faces-plan.json

Worker needs faces-plan.json, the existing conversation/ and reserve/ folders,
prime/conversation_{pack,crop,face}.py and the conversation_crop dependencies.
No query texts, transcript downloads, private data, encoder or GPU are needed.
    python -Bu prime/conversation_face.py --public-data-only prepare --workers 3
    python -B prime/conversation_face.py --public-data-only verify --faces-sha256 DIGEST

Read 29 public video-only member ranges, or use --video-dir with existing
silent_train_NNN.mp4 / silent_eval_NNN.mp4 files. Failures stay in the index
with zero frames and a null digest so the reader can fall back to mouth-only.
"""
import argparse
from concurrent.futures import ProcessPoolExecutor
from hashlib import file_digest, sha256
import json
import multiprocessing
import os
from pathlib import Path
import tarfile
import tempfile

import numpy as np

if __package__:
    from . import conversation_crop as crop, conversation_pack as pack
else:
    import conversation_crop as crop
    import conversation_pack as pack

require, encode = pack.require, pack.encode
PLAN = "dccea5a01f347130bc4a13e30ac8c9c783ec3727ea70dbca11e461e0dffc3074"
TRAIN = "f38180cd91425693921f622aea17382bd715d5d828e1f00c45e9bae70b1bcb47"
MANIFEST = "147142e9a340aa532507513a87fdb2d47b495548e29670a3dcc8119b3cbb389b"
INVENTORY = "f64235d3aadc49503ccca95c9da7c7675c9c9b664c868adb615487312dc83f4a"
INDEX = "f1aca49c40d5c6cbd3fba7a6cfabd2661bc41aabea685c12beb99a5dcf50c70a"
REPEAT_FIRST = "train_02952"
SOURCE = """Ruidong Zhang, Jiacheng Liu, François Guimbretière, Cheng Zhang (2026).
Data from SoniSpeech: A Large-Scale Open-Vocabulary Tri-Modal Dataset for
Wearable Silent Speech Interfaces. Cornell University Library eCommons.
https://doi.org/10.7298/xjjr-9m85
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
Noncommercial research, one participant. Public, silent, video-only data.
Supplementary grayscale face crops on the original 25 Hz mouth timeline.
MediaPipe landmarks at 5 Hz and endpoints. Interpolate box coordinates,
smooth over 9 frames, scale by 1.6 and retain the center 88 of 96 pixels.
No query references. Keep all missing faces in the mouth-only denominator.
"""


def read(path):
    require(path.is_file() and not path.is_symlink(), "Expected a regular public artifact")
    return path.read_bytes()


def pinned(path, digest):
    raw = read(path)
    require(sha256(raw).hexdigest() == digest, "Public metadata digest mismatch")
    return json.loads(raw)


def build_plan(public):
    """Use only prior public metadata and cue times. Never read a held transcript."""
    if __package__:
        from . import session_reserve as reserve
    else:
        import session_reserve as reserve
    plan = pack.read_plan(public / "conversation/plan.json")
    archive = public / "frontier/conversation-mix/conversation.tar"
    with tarfile.open(archive, "r:") as z:
        def meta(name, digest):
            entry = z.getmember("conversation/" + name + ".json")
            require(entry.isfile() and entry.size < 1_000_000, "Invalid training metadata")
            raw = z.extractfile(entry).read()
            require(sha256(raw).hexdigest() == digest, "Training archive changed")
            return json.loads(raw)
        manifest = meta("manifest", MANIFEST)
        inventory = meta("inventory", INVENTORY)
    order = [r["id"] for r in manifest]
    require(len(order) == 300, "Missing training rows")
    records = []
    for src, report in zip(plan["sessions"][:len(inventory)], inventory, strict=True):
        n = src["session"]
        require(n == report["session"] and report["task_sha256"] == crop.TASK_SHA, "Training crop mismatch")
        items = []
        for pick, note in zip(src["picks"], report["rows"], strict=True):
            key = pack.key(n, pick[0])
            require(note["id"] == key, "Training ID mismatch")
            if key in order:
                items.append([key, pick[2], pick[3], note["frames"], note["sha256"]])
        records.append(dict(name=f"silent_train_{n:03}", uid=src["uid"], total=src["total"],
                            offset=src["offset"], length=src["video_bytes"], crc32=src["crc32"],
                            sha256=report["mp4_sha256"], items=items))

    root = public / "reserve"
    index = pinned(root / "index.json", INDEX)
    require(len(index) == 224 and sum(r["role"] == "fit" for r in index) == 24 and
            all("reference" not in r for r in index if r["role"] == "check"), "Unexpected reserve roles")
    lookup = {r["id"]: r for r in index}
    order.extend(lookup)
    catalog = reserve.catalog(root, False)
    audit = pinned(root / "audit.json", reserve.AUDIT)
    for name, meta in sorted(audit["sources"].items()):
        uid, video, _ = catalog[name]
        timings = pinned(root / (name + ".cues"), meta["cues_sha256"])
        items = []
        for t in timings:
            require(set(t) == {"id", "start", "end"}, "Timing file must not contain text")
            r = lookup[t["id"]]
            items.append([t["id"], round(1000*t["start"]), round(1000*t["end"]), r["frames"], r["sha256"]])
        records.append(dict(name=name, uid=uid, total=reserve.ARCHIVES[uid], offset=video.header_offset,
                            length=video.file_size, crc32=video.CRC, sha256=meta["video_sha256"], items=items))
    items = [r for s in records for r in s["items"]]
    require(len(records) == 29 and len(set(order)) == len(items) == 524 and
            {r[0] for r in items} == set(order) and sum(r[3] for r in items) == 51956,
            "Expected all original training, enrollment and test clips")
    return dict(version=1, order=order, sources=records)


def mouth_check(plan, train, reserve):
    """Bind every crop to its original slot count and digest, without loading text."""
    folders = {k: train if i < 300 else reserve for i, k in enumerate(plan["order"])}
    for src in plan["sources"]:
        for key, _, _, frames, digest in src["items"]:
            data = read(folders[key] / (key + ".gray"))
            require(len(data) == 7744 * frames and sha256(data).hexdigest() == digest,
                    "Wrong mouth archive or frame count")
            if key == REPEAT_FIRST:
                require(data[:7744] == data[7744:15488], "Expected a duplicated leading support slot")


def movie(src, temp, videos):
    """Bounded request ends after MP4 bytes, before the next ZIP header."""
    name = f"SoniSpeech_{src['name'][:-4]}/session_{src['name'][-3:]}/video.mp4".encode()
    size = src["length"]
    path = videos / (src["name"] + ".mp4") if videos else None
    if path is None or not path.exists():
        path = temp / "video.mp4"
        with pack.response(src["uid"], src["total"], src["offset"], 58 + len(name) + size) as response:
            pack.header(response, name, size, src["crc32"])
            with path.open("xb") as out:
                left = size
                while left:
                    block = response.read(min(left, 1 << 20))
                    require(block, "Incomplete public MP4")
                    out.write(block)
                    left -= len(block)
            require(not response.read(1), "Extra bytes after video")
    require(path.is_file() and not path.is_symlink() and path.stat().st_size == size, "Invalid MP4 file")
    with path.open("rb") as stream:
        require(file_digest(stream, "sha256").hexdigest() == src["sha256"], "Public video hash mismatch")
    return path


def face_box(worker, frame):
    preview = worker.reformat.reformat(frame, width=512, height=288, format="rgb24",
                                        interpolation="FAST_BILINEAR").to_ndarray()
    image = worker.mp.Image(image_format=worker.mp.ImageFormat.SRGB, data=np.ascontiguousarray(preview))
    faces = worker.detector.detect(image).face_landmarks
    if len(faces) > 1:
        raise crop.TrackingError("multiple_faces")
    if not faces:
        return None
    xy = np.array([(p.x * 960, p.y * 540) for p in faces[0]])
    lo, hi = xy.min(axis=0), xy.max(axis=0)
    side = max(hi - lo)
    if not np.isfinite(xy).all() or side < 64 or side > 540:
        raise crop.TrackingError("invalid_face_box")
    return np.array([*(lo + hi) / 2, side])


def smooth(probes, count):
    """Linearly interpolate box coordinates. Nine-frame centered mean with edge padding."""
    indices = sorted(probes)
    if (not indices or indices[0] > 5 or count - 1 - indices[-1] > 5
            or any(b - a > 10 for a, b in zip(indices, indices[1:]))):
        raise crop.TrackingError("face_gap")
    boxes = np.stack([probes[i] for i in indices])
    if np.any(np.abs(np.diff(boxes, axis=0)) > .4 * boxes[:-1, 2:]):
        raise crop.TrackingError("unstable_face")
    slots = np.arange(count)
    interpolated = np.column_stack([np.interp(slots, indices, col) for col in boxes.T])
    padded = np.pad(interpolated, ((4, 4), (0, 0)), mode="edge")
    return np.lib.stride_tricks.sliding_window_view(padded, 9, axis=0).mean(axis=2)


def render(cv, frame, box):
    plane = frame.planes[0]
    raw = np.ndarray((1080, 1920), dtype=np.uint8, buffer=plane, strides=(plane.line_size, 1))
    half = cv.resize(raw, (960, 540), interpolation=cv.INTER_AREA)
    x, y, size = box
    step = 1.6 * size / 96
    matrix = np.array([[step, 0., x - 44 * step], [0., step, y - 44 * step]])
    pixels = cv.warpAffine(half, matrix, (88, 88), flags=cv.INTER_LINEAR | cv.WARP_INVERSE_MAP,
                           borderMode=cv.BORDER_REPLICATE)
    return pixels if frame.color_range == 2 or frame.format.name == "yuvj420p" else cv.LUT(pixels, crop.FULL_RANGE)


def face_clip(worker, key, frames, times, expected):
    selected = [frames[i] for i in crop.timeline(times)]
    require(len(selected) == expected and all(f.format.name in ("yuv420p", "yuvj420p", "nv12") and
            f.rotation == 0 and (f.width, f.height) == (1920, 1080) for f in selected), "Mouth timing mismatch")
    # A replay of the frozen Vision extractor reproduced this support crop
    # byte-for-byte. Tracking failed only at slot 0, then backfilled from 1.
    if key == REPEAT_FIRST:
        selected[0] = selected[1]
    indices = sorted(set(range(0, expected, 5)) | {expected - 1})
    probes = {i: b for i in indices if (b := face_box(worker, selected[i])) is not None}
    if 2 * len(probes) < len(indices):
        raise crop.TrackingError("low_face_coverage")
    boxes = smooth(probes, expected)
    data = np.stack([render(worker.cv, f, b) for f, b in zip(selected, boxes, strict=True)])
    if key == REPEAT_FIRST:
        data[0] = data[1]
    if np.min(data.std(axis=(1, 2))) < 3:
        raise crop.TrackingError("flat_face")
    return data.tobytes()


def process(job):
    import av
    src, cache, videos = job
    target = cache / src["name"]
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        temp = Path(tmp)
        ready = temp / "ready"
        ready.mkdir()
        details = []
        with av.open(str(movie(src, temp, videos)), format="mp4") as container:
            stream = container.streams.video[0]
            last_ms = round(1000 * stream.duration * stream.time_base)
            picks = [(k, 0, start, end, None) for k, start, end, _, _ in src["items"]]
            windows = pack.windows(container, picks, last_ms)
            for item, (key, frames, times) in zip(src["items"], windows, strict=True):
                require(item[0] == key, "Pair order mismatch")
                try:
                    data = face_clip(pack.cropper, key, frames, times, item[3])
                except crop.TrackingError as exc:
                    details.append(dict(id=key, frames=0, sha256=None, failure=str(exc)))
                else:
                    (ready / (key + ".face")).write_bytes(data)
                    details.append(dict(id=key, frames=item[3], sha256=sha256(data).hexdigest()))
                del frames
        (ready / "report.json").write_bytes(encode(dict(plan=PLAN, rows=details)))
        ready.rename(target)
    return src["name"]


def validate(folder, plan, checksum):
    rows = pinned(folder / "index.json", checksum)
    require([r["id"] for r in rows] == plan["order"] and read(folder / "SOURCE.txt") == SOURCE.encode(),
            "Incomplete face cohort or changed credit")
    lengths = {r[0]: r[3] for s in plan["sources"] for r in s["items"]}
    seen, names = set(), {"index.json", "SOURCE.txt"}
    for r in rows:
        require(set(r) == {"id", "frames", "sha256"}, "Unexpected fields in anonymous face index")
        if r["frames"] == 0:
            require(r["sha256"] is None, "Nonempty hash on a missing face")
            continue
        name = r["id"] + ".face"
        data = read(folder / name)
        require(r["frames"] == lengths[r["id"]] and len(data) == 7744 * r["frames"]
                and sha256(data).hexdigest() == r["sha256"] and r["sha256"] not in seen,
                "Face digest, timeline or duplication failure")
        names.add(name)
        seen.add(r["sha256"])
    require(names == {p.name for p in folder.iterdir()}, "Extra files in face sidecar")
    return dict(faces_sha256=checksum, clips=len(rows), tracked=len(seen),
                frames=sum(r["frames"] for r in rows), missing=len(rows)-len(seen))


def publish(cache, folder, plan):
    reports = {}
    for src in plan["sources"]:
        sub = cache / src["name"]
        receipt = json.loads(read(sub / "report.json"))
        require(receipt["plan"] == PLAN, "Mixed face cache")
        for item, r in zip(src["items"], receipt["rows"], strict=True):
            require(r["id"] == item[0], "Unexpected cached face")
            reports[r["id"]] = sub, r
    with tempfile.TemporaryDirectory(dir=folder.parent) as tmp:
        output = Path(tmp) / "ready"
        output.mkdir()
        rows = []
        for key in plan["order"]:
            sub, r = reports[key]
            rows.append({k: r[k] for k in ("id", "frames", "sha256")})
            if r["frames"]:
                name = key + ".face"
                os.link(sub / name, output / name)
        payload = encode(rows)
        (output / "index.json").write_bytes(payload)
        (output / "SOURCE.txt").write_text(SOURCE, encoding="utf-8")
        summary = validate(output, plan, sha256(payload).hexdigest())
        output.rename(folder)
    return summary


def main():
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("action", choices=("plan", "prepare", "verify"))
    cli.add_argument("--public", type=Path, default=Path("/tmp/ls5k"))
    cli.add_argument("--plan", type=Path, default=Path("faces-plan.json"))
    cli.add_argument("--train", type=Path, default=Path("conversation"))
    cli.add_argument("--reserve", type=Path, default=Path("reserve"))
    cli.add_argument("--out", type=Path, default=Path("faces"))
    cli.add_argument("--cache", type=Path, default=Path("face-cache"))
    cli.add_argument("--video-dir", type=Path)
    cli.add_argument("--workers", type=int, choices=range(1, 7), default=3)
    cli.add_argument("--faces-sha256")
    args = cli.parse_args()
    if args.action == "plan":
        payload = encode(build_plan(args.public))
        require(sha256(payload).hexdigest() == PLAN, "Public face source plan changed")
        with args.plan.open("xb") as f:
            f.write(payload)
        print("Plan", PLAN, flush=True)
        return
    plan = pinned(args.plan, PLAN)
    mouth_check(plan, args.train, args.reserve)
    if args.action == "verify":
        result = validate(args.out, plan, args.faces_sha256)
    else:
        require(not args.out.exists() and not args.out.is_symlink(), "Use a fresh face folder")
        args.cache.mkdir(parents=True, exist_ok=True)
        task = crop.fetch_task(args.cache / "face_landmarker.task")
        jobs = [(s, args.cache, args.video_dir) for s in plan["sources"] if not (args.cache / s["name"]).exists()]
        for var in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS"):
            os.environ[var] = "1"
        with ProcessPoolExecutor(args.workers, mp_context=multiprocessing.get_context("spawn"),
                                 initializer=pack.initialize, initargs=(task,)) as pool:
            for name in pool.map(process, jobs):
                print("Prepared", name, flush=True)
        result = publish(args.cache, args.out, plan)
    print(encode(result).decode(), flush=True)


if __name__ == "__main__":
    main()
