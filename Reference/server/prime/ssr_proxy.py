"""Build a blind SSR7000 proxy on a public worker. No prompts or model needed.

    python -Bu ssr_proxy.py --public-data-only prepare ssr --plan ssr-plan.json --cache ssr-cache
    python -Bu ssr_proxy.py --public-data-only verify ssr --index-sha256 <digest>

Prepare requires NumPy, PyAV and headless OpenCV. Verify uses the standard
library. Interrupted downloads resume from disk and are checked before use.
Only copy this script and ssr-plan.json to the worker. The separate Mac
reporter handles the provisional prompt association and all text scoring.
"""
import argparse
from hashlib import file_digest, sha256
import io
import json
import os
from pathlib import Path
import re
import signal
import tarfile
import tempfile
import time
import urllib.error
import urllib.request

PROXY = "SSR7000 provisional TIMIT proxy"
PLAN = "1bc25d27e19a5305bc430800d81a31e8041b76980610dff932bc2f7d15b016c2"
URL = "https://zenodo.org/api/records/16934924/files/proxies_dataset_v1.tar.gz/content"
SIZE = 2_489_140_260
MD5 = "4bd6641735c67d78ace90c1f42082c36"  # Publisher's transport checksum.
FILES = "c225858f2657a4aab0959ff7b0e744059160edc766a766a99c409cfc7d892940"
SUMS = "8f99576dfaf38969a943c775fc114f55d9f62929bc0bf11828ec072e18169fcc"
CLIPS = "1268a1742f6600f0448959e26209c2c5b958e42bcdc022c65f611d75ebc61562"
PREFIX = "proxies_dataset_v1/"
IDS = tuple(f"ssr_{i:03}" for i in range(128))
FRAME = 88 * 88
SOURCE = f"""{PROXY}. Noncommercial research only.
Naoki Kimura and colleagues, SSR7000 (2022), https://aclanthology.org/2022.lrec-1.741/
Video proxies by Naoki Kimura, https://doi.org/10.5281/zenodo.16934924
Original CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
Deposit CC BY 4.0 https://creativecommons.org/licenses/by/4.0/
Only lip video, lower half of the composite, corrected aspect, fixed 60 to 25
Hz timing assumption and 88x88 grayscale center crop. No audio decoded.
One helmet camera speaker. Numbering is provisional. Prompt overlap possible.
Plan SHA256 {PLAN}
Selected source SHA256 list digest {CLIPS}
""".encode()


def require(ok, why):
    if not ok:
        raise ValueError(f"{PROXY} — {why}")


def encode(data):
    return json.dumps(data, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def checked(path, cap, pin=None):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= cap,
            "missing, linked or oversized file")
    data = path.read_bytes()
    require(pin is None or sha256(data).hexdigest() == pin, "changed input digest")
    return data


def publish(path, data):
    """Atomic, immutable writes. A resumed run must produce identical bytes."""
    if path.is_symlink() or path.exists():
        require(checked(path, len(data)) == data, "existing output differs")
        return
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        src = Path(tmp) / "data"
        src.write_bytes(data)
        os.link(src, path)


def request_range(url, start, end, size):
    span = f"bytes {start}-{end}/{size}"
    request = urllib.request.Request(url, headers={"Range": f"bytes={start}-{end}",
                                                   "Accept-Encoding": "identity"})
    reply = urllib.request.urlopen(request, timeout=90)
    if not (reply.status == 206 and reply.geturl().startswith("https://")
            and reply.headers.get("Content-Range") == span
            and reply.headers.get("Content-Encoding", "identity").lower() == "identity"
            and int(reply.headers.get("Content-Length", end-start+1)) == end-start+1):
        reply.close()
        raise ValueError(f"{PROXY} — wrong byte range")
    return reply


def acquire(cache, limit):
    """Bounded, resumable public archive acquisition with no archive extraction."""
    path = cache / "proxies_dataset_v1.tar.gz"
    require(not path.is_symlink() and (not path.exists() or path.is_file()), "unsafe archive path")
    start = path.stat().st_size if path.exists() else 0
    require(0 <= SIZE - start <= limit, "archive size or byte budget")
    for attempt in range(4):
        if start == SIZE:
            break
        try:
            # One contiguous range, with no whole-file retries after disconnection.
            with request_range(URL, start, SIZE-1, SIZE) as reply, path.open("ab") as f:
                while start < SIZE:
                    block = reply.read(min(1024**2, SIZE-start))
                    if not block:
                        raise OSError("truncated download")
                    require(start + len(block) <= SIZE, "oversize archive")
                    f.write(block)
                    start += len(block)
                    if start // 2**28 != (start-len(block)) // 2**28:
                        print(PROXY, "downloaded", start, flush=True)
        except (OSError, urllib.error.URLError):
            if attempt == 3:
                raise
            start = path.stat().st_size if path.exists() else 0
            time.sleep(3 * (attempt + 1))
    require(path.stat().st_size == SIZE, "incomplete archive")
    with path.open("rb") as stream:
        require(file_digest(stream, "md5").hexdigest() == MD5,
                "archive checksum mismatch, remove the invalid cache before retrying")
    return path


def plan_entries(raw):
    require(sha256(raw).hexdigest() == PLAN, "unrecognized blind plan")
    plan = json.loads(raw)
    require(len(plan) == len(IDS), "incomplete plan")
    result = {}
    for key, row in zip(IDS, plan, strict=True):
        n = row["number"]
        require(set(row) == {"id", "number"} and row["id"] == key and type(n) is int
                and 3 <= n <= 2342, "invalid plan row")
        result[f"{PREFIX}proxies/lip/timit/timit-{n}.mp4"] = key
    require(len(result) == len(IDS), "duplicate member")
    return result


def videos(path, entries):
    """Read only pinned metadata and selected regular files, never unpack to a path."""
    expected, found = {}, set()
    listed = False
    with tarfile.open(path, mode="r|gz", bufsize=1024**2) as archive:
        for item in archive:
            name = item.name
            if name not in entries and name not in (PREFIX+"FILES.txt", PREFIX+"sha256sums.txt"):
                continue
            require(item.isfile() and not item.issparse() and 0 < item.size <= 10 * 1024**2,
                    "invalid member type or size")
            data = archive.extractfile(item).read()
            require(len(data) == item.size, "truncated member")
            digest = sha256(data).hexdigest()
            if name == PREFIX + "FILES.txt":
                require(not listed and digest == FILES and
                        set(entries) <= {PREFIX+x.removeprefix("./") for x in data.decode().splitlines()},
                        "file listing mismatch")
                listed = True
            elif name == PREFIX + "sha256sums.txt":
                require(listed and not expected and digest == SUMS, "checksum list mismatch")
                sums = {name.removeprefix("release/"): value for value, name in
                        (line.split("  ", 1) for line in data.decode().splitlines())}
                expected = {member: sums[member] for member in entries}
                raw = b"".join(bytes.fromhex(x) for x in expected.values())
                require(len(set(expected.values())) == len(entries) and sha256(raw).hexdigest() == CLIPS,
                        "unexpected source cohort")
            else:
                require(name not in found and expected.get(name) == digest, "duplicate or altered clip")
                found.add(name)
                yield entries[name], data
    require(found == set(entries), "incomplete video set")


def crop(lower):
    """Independent implementation of the Hush r6_silent_ssr proxy geometry.

    The bottom 128x64 corresponds to a 640x480 camera. Look for the dark
    horizontal lip seam within a central search area of the temporal median.
    The upper half (ultrasound) must already have been removed.
    """
    import cv2
    import numpy as np

    require(lower.shape[1:] == (64, 128) and lower.dtype == np.uint8, "unexpected camera pixels")
    n = len(lower) * 25 // 60
    if not 8 <= n <= 375:
        return b""
    median = np.median(lower[::4], axis=0).astype(np.float32)
    region = cv2.GaussianBlur(median, (0, 0), 1.5)[14:54, 20:108]
    darkness = np.maximum(cv2.GaussianBlur(region, (0, 0), 9) - region, 0)
    darkness[darkness < np.percentile(darkness, 92)] = 0
    moments = cv2.moments(darkness)
    if moments["m00"] <= 1e-6 or not np.any(lower != lower[0]):
        return b""
    cx = 20 + moments["m10"] / moments["m00"]
    cy = 14 + moments["m01"] / moments["m00"]
    # Map directly into the inner 88 pixels of the published 96-pixel canvas.
    transform = np.array([[.62, 0, 44 - .62*cx], [0, .93, 44 - .93*cy]], dtype=np.float64)
    ticks = np.rint(np.arange(n) * 60 / 25).astype(int)
    raw = np.stack([cv2.warpAffine(lower[i], transform, (88, 88), flags=cv2.INTER_AREA,
                                   borderMode=cv2.BORDER_REPLICATE) for i in ticks])
    return raw.tobytes() if np.any(raw != raw[0]) else b""


def pixels(data):
    import av
    import cv2
    import numpy as np

    with av.open(io.BytesIO(data), mode="r", format="mp4") as media:
        require(len(media.streams) == len(media.streams.video) == 1, "expected video only")
        video = media.streams.video[0]
        codec = video.codec_context
        require(codec.name in {"h264", "hevc"}
                and (codec.width, codec.height) == (128, 128)
                and video.average_rate is not None and abs(float(video.average_rate)-30) < .2,
                "unexpected proxy video format")
        codec.thread_count = 1
        frames = []
        for frame in media.decode(video):
            require((frame.width, frame.height) == (128, 128) and len(frames) < 2400,
                    "unexpected frame format or duration")
            bgr = frame.to_ndarray(format="bgr24")
            frames.append(cv2.cvtColor(bgr[64:], cv2.COLOR_BGR2GRAY))
        if video.frames and video.frames != len(frames):
            return b""
    return crop(np.stack(frames)) if frames else b""


def validate_index(rows):
    require(isinstance(rows, list) and len(rows) == len(IDS), "wrong index length")
    seen = set()
    for key, row in zip(IDS, rows, strict=True):
        require(isinstance(row, dict) and set(row) == {"id", "path", "frames", "sha256"}
                and row["id"] == key and row["path"] == key+".gray", "wrong blind index schema or order")
        count, pin = row["frames"], row["sha256"]
        require(type(count) is int and (count == 0 and pin is None or
                8 <= count <= 375 and isinstance(pin, str)
                and re.fullmatch("[a-f0-9]{64}", pin) and pin not in seen), "bad or duplicate track")
        seen.add(pin)
    require(seen - {None}, "no trackable video in proxy")
    return rows


def verify(root, index_sha256):
    require(root.is_dir() and not root.is_symlink(), "invalid proxy folder")
    data = checked(root / "index.json", 65536, index_sha256)
    rows = validate_index(json.loads(data))
    require(data == encode(rows), "noncanonical proxy index")
    names = {"index.json", "SOURCE.txt"}
    require(checked(root / "SOURCE.txt", 4096) == SOURCE, "missing provenance")
    for row in rows:
        if row["frames"]:
            size = row["frames"] * FRAME
            require(len(checked(root / row["path"], size, row["sha256"])) == size, "wrong frame count")
            names.add(row["path"])
    require({x.name for x in root.iterdir()} == names, "unexpected file in proxy")
    return rows


def prepare(root, plan, cache, limit):
    import av
    import cv2

    cv2.setNumThreads(1)
    entries = plan_entries(checked(plan, 16384))
    for folder in (root, cache):
        require(not folder.is_symlink(), "linked folder")
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    require(root.resolve() != cache.resolve() and not cache.resolve().is_relative_to(root.resolve()),
            "cache must be outside the blind folder")
    path = acquire(cache, limit)
    result = {}
    for key, data in videos(path, entries):
        try:
            frames = pixels(data)
        except av.error.InvalidDataError:
            # A corrupt release video still contributes its full deletion count.
            # A changed checksum or unsupported camera layout is a hard failure.
            frames = b""
        if frames:
            publish(root / (key+".gray"), frames)
        result[key] = dict(id=key, path=key+".gray", frames=len(frames)//FRAME,
                           sha256=sha256(frames).hexdigest() if frames else None)
    index = encode(validate_index([result[k] for k in IDS]))
    publish(root / "SOURCE.txt", SOURCE)
    publish(root / "index.json", index)
    return sha256(index).hexdigest()


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    sub = cli.add_subparsers(dest="action", required=True)
    build = sub.add_parser("prepare")
    build.add_argument("root", type=Path)
    build.add_argument("--plan", type=Path, required=True)
    build.add_argument("--cache", type=Path, required=True)
    build.add_argument("--max-mb", type=int, default=2500)
    build.add_argument("--max-seconds", type=int, default=900)
    check = sub.add_parser("verify")
    check.add_argument("root", type=Path)
    check.add_argument("--index-sha256", required=True)
    args = cli.parse_args()
    os.umask(0o077)
    if args.action == "prepare":
        require(0 <= args.max_mb <= 2500 and 1 <= args.max_seconds <= 1200, "unsafe resource budget")
        signal.alarm(args.max_seconds)
        pin = prepare(args.root, args.plan, args.cache, args.max_mb * 1_000_000)
    else:
        pin = args.index_sha256
    rows = verify(args.root, pin)
    print(json.dumps(dict(study=PROXY, clips=len(rows), frames=sum(r["frames"] for r in rows),
                          missing=sum(not r["frames"] for r in rows), index_sha256=pin)))


if __name__ == "__main__":
    main()
