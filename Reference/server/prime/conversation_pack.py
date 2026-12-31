"""Prepare short, public silent SoniSpeech training examples. No model fitting.

Local, offline (the historical public manifests and train transcripts are required):
    python -B prime/conversation_pack.py --public-data-only plan --plan /tmp/ls5k/conversation/plan.json

Send only the plan and conversation_{pack,crop}.py to the public worker.
With PyAV and the dependencies listed in conversation_crop.py, from /work:
    python -Bu prime/conversation_pack.py --public-data-only prepare --count 300 --max-mb 1800
    python -B prime/conversation_pack.py --public-data-only verify --count 300

Each session gets one bounded Cornell range (silent MP4 and JSON, no audio).
Keep conversation-cache/ for resumption. Only whole, verified cue results
enter conversation/. The speaker is shared with the SoniSpeech benchmark.
Use this mixture to study transfer on other speakers, never as a zero-shot
SoniSpeech baseline. Preserve SOURCE.txt. Noncommercial research only.
"""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from fractions import Fraction
from hashlib import sha256
import json
import multiprocessing as mp
from multiprocessing.util import Finalize
import os
from pathlib import Path
import re
import struct
import tempfile
import urllib.request
import zlib

PLAN = "2ab269d3865a677117ea1862f0b9a03e00f80138fcfc779e2e2c2e0f35f38b8e"
TRAIN = "2cb4de1fa48703f941457d8b1ae427d231919706187b2b129ef9449c4ca29d59"
TASK = "64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff"
RECIPE = "soni-mediapipe-v1"
SOURCE = """Ruidong Zhang, Jiacheng Liu, François Guimbretière, Cheng Zhang (2026).
Data from SoniSpeech: A Large-Scale Open-Vocabulary Tri-Modal Dataset for
Wearable Silent Speech Interfaces. Cornell University Library eCommons.
https://doi.org/10.7298/xjjr-9m85
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
One speaker, SoniSpeech_silent_train only. No audio. Noncommercial research.
Selected short, labeled training cues. Original H.264 presentation timestamps,
MediaPipe landmark alignment, 88 x 88 grayscale mouth crops at 25 Hz.
Source members, transformations and hashes are recorded in inventory.json.
"""


def require(ok, why):
    if not ok:
        raise ValueError(why)


def encode(data):
    return json.dumps(data, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def key(number, index):
    return f"train_{(number-1)*50+index:05}"


def normalize(text):
    return "".join(re.findall(r"\w+", text.casefold())).replace("_", "")


def cue(index, item):
    words = len(re.findall(r"\w+", item["transcript"].casefold()))
    return [index, words, round(1000 * item["start"]), round(1000 * item["end"]),
            sha256(item["transcript"].encode()).hexdigest()]


def exclusion(k, item, old_session, support_session, seen):
    text = item["transcript"]
    if not 5 <= len(re.findall(r"\w+", text.casefold())) <= 10:
        return "length"
    # Exact train/eval cross-split match from the pinned public release audit.
    # With the complete TRAIN fingerprint checked, no held transcript is needed.
    if k == "train_01446":
        return "eval_match"
    if normalize(text) in seen:
        return "prior_text"
    if support_session:
        return "support_session"
    if old_session:
        return "partly_used_session"
    # Use the first 140 as in the initial study. This is not a video-quality finding.
    if int(k[-5:]) >= 140 * 50:
        return "late_session"
    if not re.fullmatch(r"[A-Za-z' ,.!?]+", text):
        return "alphabet"
    return None


def build_plan(cache, public):
    # Only the plan builder needs local study code and pinned historical metadata.
    if __package__:
        from . import session_reserve as prior
    else:
        import session_reserve as prior
    entries = prior.catalog(cache, False)
    history, seen, _ = prior.history(cache, public, False)
    old = {int(k[-5:]) // 50 + 1 for k in history if k.startswith("train_")}
    files = [cache / f"silent_train_{n:03}.json" for n in range(1, 161)]
    prior.check(files, TRAIN)
    sessions, excluded, unique = [], Counter(), set()
    for n, path in enumerate(files, 1):
        uid, video, transcript = entries[f"silent_train_{n:03}"]
        raw = path.read_bytes()
        rows = json.loads(raw)
        require(zlib.crc32(raw) == transcript.CRC and len(raw) == transcript.file_size and
                list(rows) == [key(n, i) for i in range(50)], "Unexpected training session")
        picks = []
        for i, (k, item) in enumerate(rows.items()):
            label = normalize(item["transcript"])
            require(label and label not in unique, "Repeated Cornell train reference")
            unique.add(label)
            why = exclusion(k, item, n in old, n in prior.FIT, seen)
            if why:
                excluded[why] += 1
            else:
                require(k not in history and .2 <= item["end"] - item["start"] <= 15, "Prior or invalid cue")
                picks.append(cue(i, item))
        if picks:
            sessions.append(dict(session=n, uid=uid, total=prior.ARCHIVES[uid],
                                 offset=video.header_offset, video_bytes=video.file_size, crc32=video.CRC,
                                 json_bytes=len(raw), json_crc32=transcript.CRC, json_sha256=sha256(raw).hexdigest(),
                                 picks=picks))
    sessions.sort(key=lambda r: (-Fraction(len(r["picks"]), r["video_bytes"]), r["session"]))
    return dict(version=1, release_sha256=TRAIN, historical_sha256=prior.HISTORY,
                archive_index_sha256=prior.TAILS, excluded=dict(excluded),
                columns=["index", "words", "start_ms", "end_ms", "reference_sha256"], sessions=sessions)


def read_plan(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size < 512_000, "Missing plan")
    raw = path.read_bytes()
    require(sha256(raw).hexdigest() == PLAN, "Plan fingerprint mismatch")
    return json.loads(raw)


def filenames(record):
    base = f"SoniSpeech_silent_train/session_{record['session']:03}/"
    return (base + "video.mp4").encode(), (base + "transcript.json").encode()


def transfer_size(record):
    video, label = filenames(record)
    return 58 + len(video) + record["video_bytes"] + 58 + len(label) + record["json_bytes"]


def prefix(sessions, count, byte_cap):
    """Minimal fixed-order prefix. No processing-time or scheduling tie-breaks."""
    batch, size, candidates = [], 0, 0
    require(count > 0, "Positive target required")
    for r in sessions:
        size += transfer_size(r)
        require(size <= byte_cap, "Transfer budget exhausted before target")
        candidates += len(r["picks"])
        batch.append(r)
        if candidates >= count:
            return batch
    raise ValueError("Insufficient eligible sessions")


def estimate(records):
    picks = [p for r in records for p in r["picks"]]
    return dict(sessions=len(records), candidates=len(picks), short=sum(p[1] <= 8 for p in picks),
                words=sum(p[1] for p in picks), milliseconds=sum(p[3]-p[2] for p in picks),
                bytes=sum(transfer_size(r) for r in records))


def response(uid, total, start, size):
    require(re.fullmatch(r"[a-f0-9-]{36}", uid) and 0 < size <= 96 * 1024**2 and 0 <= start <= total - size,
            "Invalid archive range")
    span = f"{start}-{start+size-1}"
    request = urllib.request.Request(f"https://ecommons.cornell.edu/server/api/core/bitstreams/{uid}/content",
                                     headers={"Range": f"bytes={span}", "Accept-Encoding": "identity"})
    reply = urllib.request.urlopen(request, timeout=120)
    if (reply.status != 206 or not reply.geturl().startswith("https://")
            or reply.headers.get("Content-Range") != f"bytes {span}/{total}"
            or reply.headers.get("Content-Length", str(size)) != str(size)
            or reply.headers.get("Content-Encoding", "identity") != "identity"):
        reply.close()
        raise ValueError("Cornell returned an unexpected range")
    return reply


def header(stream, name, size, checksum):
    raw = stream.read(58 + len(name))
    require(len(raw) == 58 + len(name) and raw[:4] == b"PK\x03\x04" and raw[6:10] == bytes(4)
            and raw[30:30+len(name)] == name
            and struct.unpack_from("<IIIHH", raw, 14) == (checksum, size, size, len(name), 28),
            "Unexpected ZIP member or split")


def download(record, video_path):
    """Read exactly two consecutive stored members, stopping before audio."""
    movie, label = filenames(record)
    size = record["video_bytes"]
    sha, crc = sha256(), 0
    with response(record["uid"], record["total"], record["offset"], transfer_size(record)) as stream:
        header(stream, movie, size, record["crc32"])
        with video_path.open("xb") as out:
            remaining = size
            while remaining:
                block = stream.read(min(1 << 20, remaining))
                require(block and (remaining != size or block[4:8] == b"ftyp"), "Invalid or truncated video")
                crc = zlib.crc32(block, crc)
                sha.update(block)
                out.write(block)
                remaining -= len(block)
        require(crc == record["crc32"], "MP4 CRC mismatch")
        header(stream, label, record["json_bytes"], record["json_crc32"])
        raw = stream.read(record["json_bytes"])
        require(len(raw) == record["json_bytes"] and not stream.read(1) and
                zlib.crc32(raw) == record["json_crc32"] and sha256(raw).hexdigest() == record["json_sha256"],
                "Transcript checksum or size mismatch")
    rows = json.loads(raw)
    require(list(rows) == [key(record["session"], i) for i in range(50)], "Incorrect training session")
    for pick in record["picks"]:
        require(cue(pick[0], rows[key(record["session"], pick[0])]) == pick, "Cue changed")
    return rows, sha.hexdigest()


def windows(container, picks, last_ms):
    """One YUV frame list at a time. Seek across long gaps, never reset between adjacent cues."""
    require(len(container.streams) == len(container.streams.video) == 1, "Expected one video track only")
    stream = container.streams.video[0]
    codec = stream.codec_context
    codec.thread_count = 1
    require((codec.name, codec.width, codec.height, stream.average_rate) == ("h264", 1920, 1080, 30)
            and stream.start_time == 0 and stream.duration, "Unexpected silent training video")
    frames = stream.duration * stream.time_base * 30
    require(frames.denominator == 1 and abs(frames - Fraction(30 * last_ms, 1000)) <= 1,
            "Transcript and track durations disagree")
    previous, decoder = 0, None
    for i, _, start, end, _ in picks:
        # Original timestamps are millisecond precision. Exact ceil gives
        # presentation times in [start, min(end, track_duration)).
        first = (30 * start + 999) // 1000
        stop = min((30 * end + 999) // 1000, int(frames))
        require(previous <= first < stop and 30 * end <= 1000 * (frames + 1), "Bad cue window")
        if decoder is None or first - previous > 90:
            pts = int(Fraction(max(0, first - 1), 30) / stream.time_base)
            container.seek(pts, stream=stream, backward=True, any_frame=False)
            decoder = iter(container.decode(video=0))
        images, times = [], []
        for frame in decoder:
            require(frame.pts is not None and (frame.width, frame.height) == (1920, 1080), "Invalid frame")
            tick = frame.pts * frame.time_base * 30
            if tick < first:
                continue
            require(tick == first + len(images), "Missing or misordered presentation time")
            images.append(frame)
            times.append(float(tick / 30))
            if len(images) == stop - first:
                break
        require(len(images) == stop - first, "Incomplete cue")
        yield i, images, times
        previous = stop


def crop_module():
    if __package__:
        from . import conversation_crop
    else:
        import conversation_crop
    require((conversation_crop.TASK_SHA, conversation_crop.RECIPE) == (TASK, RECIPE), "Unexpected crop recipe")
    return conversation_crop


def initialize(task_path):
    global cropper
    cropper = crop_module().Cropper(task_path=task_path)
    Finalize(None, cropper.close, exitpriority=10)


def session_folder(cache, r):
    return cache / f"session_{r['session']:03}"


def prepare_session(job):
    import av
    crop = crop_module()
    cache, r = job
    destination = session_folder(cache, r)
    n = r["session"]
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        video = Path(tmp) / "video.mp4"
        rows, video_sha = download(r, video)
        current = Path(tmp) / "processed"
        current.mkdir()
        records = []
        with av.open(str(video), format="mp4") as container:
            last_ms = round(1000 * rows[key(n, 49)]["end"])
            for i, frames, times in windows(container, r["picks"], last_ms):
                name = key(n, i)
                row = dict(id=name, source_frames=len(frames), reference=rows[name]["transcript"])
                try:
                    data = cropper.crop(frames, times)
                except crop.TrackingError:
                    row.update(excluded="tracking", tracking=cropper.last_report)
                else:
                    count, remainder = divmod(len(data), 7744)
                    require(not remainder and 5 <= count <= 375, "Invalid crop")
                    (current / (name + ".gray")).write_bytes(data)
                    row.update(frames=count, sha256=sha256(data).hexdigest(), tracking=cropper.last_report)
                records.append(row)
                del frames
        report = dict(plan_sha256=PLAN, session=n, mp4_sha256=video_sha, recipe=RECIPE, task_sha256=TASK,
                      rows=records)
        (current / "session.json").write_bytes(encode(report))
        current.rename(destination)
    return n


def collect(cache, records):
    """Enforce the planned order and distinct takes even after parallel or resumed work."""
    kept, sessions, seen, skipped = [], [], set(), Counter()
    for r in records:
        folder = session_folder(cache, r)
        status = folder / "session.json"
        require(not folder.is_symlink() and not status.is_symlink(), "Linked session cache")
        receipt = json.loads(status.read_bytes())
        require((receipt["plan_sha256"], receipt["session"], receipt["recipe"], receipt["task_sha256"])
                == (PLAN, r["session"], RECIPE, TASK) and re.fullmatch("[a-f0-9]{64}", receipt["mp4_sha256"]),
                "Session cache does not match training plan")
        report = {k: v for k, v in receipt.items() if k != "rows"}
        report["rows"] = []
        for row, pick in zip(receipt["rows"], r["picks"], strict=True):
            name = key(r["session"], pick[0])
            require(row["id"] == name and sha256(row["reference"].encode()).hexdigest() == pick[4],
                    "Incorrect cue identity")
            note = {k: v for k, v in row.items() if k != "reference"}
            report["rows"].append(note)
            if "excluded" in row:
                require(row["excluded"] == "tracking", "Unexpected exclusion")
            elif row["sha256"] in seen:
                note["excluded"] = "duplicate"
            else:
                seen.add(row["sha256"])
                kept.append((folder / (name + ".gray"), dict(id=name, reference=row["reference"]), note))
            if "excluded" in note:
                skipped[note["excluded"]] += 1
        sessions.append(report)
    return kept, sessions, skipped


def fingerprint(folder, manifest, notes, planned):
    """Same ordered video and reference fingerprint as prime.finetune.dataset."""
    digest, hashes, labels = sha256(), set(), set()
    for row, note in zip(manifest, notes, strict=True):
        name = row["id"]
        require(set(row) == {"id", "reference"} and name in planned and name == note["id"], "Wrong output cue")
        text = normalize(row["reference"])
        label_sha = sha256(row["reference"].encode()).digest()
        require(text and text not in labels and label_sha.hex() == planned[name][4], "Repeated or changed label")
        labels.add(text)
        file = folder / (name + ".gray")
        require(not file.is_symlink() and file.is_file() and 5 <= note["frames"] <= 375 and
                file.stat().st_size == note["frames"] * 7744, "Unexpected crop length")
        image_sha = sha256(file.read_bytes()).digest()
        require(image_sha.hex() == note["sha256"] and image_sha not in hashes, "Repeated or changed crop")
        hashes.add(image_sha)
        digest.update(image_sha + label_sha)
    require({p.name for p in folder.glob("*.gray")} == {r["id"] + ".gray" for r in manifest},
            "Unexpected extra crops")
    return digest.hexdigest()


def summarize(folder, sessions, manifest, inventory):
    count = len(manifest)
    require(0 < len(inventory) <= len(sessions), "Bad session inventory")
    records = sessions[:len(inventory)]
    planned, accepted, skipped = {}, [], Counter()
    for record, report in zip(records, inventory, strict=True):
        n = record["session"]
        require((report["plan_sha256"], report["session"], report["recipe"], report["task_sha256"])
                == (PLAN, n, RECIPE, TASK) and re.fullmatch("[a-f0-9]{64}", report["mp4_sha256"]),
                "Incorrect session provenance")
        for note, pick in zip(report["rows"], record["picks"], strict=True):
            name = key(n, pick[0])
            require(note["id"] == name, "Unexpected cue order")
            planned[name] = pick
            if "excluded" in note:
                require(note["excluded"] in ("tracking", "duplicate"), "Unknown exclusion")
                skipped[note["excluded"]] += 1
            else:
                accepted.append(note)
    require(count and len(accepted) >= count, "Missing successful crops")
    notes = accepted[:count]
    dataset = fingerprint(folder, manifest, notes, planned)
    return dict(plan_sha256=PLAN, dataset_sha256=dataset, clips=count, speakers=1,
                manifest_sha256=sha256(encode(manifest)).hexdigest(),
                inventory_sha256=sha256(encode(inventory)).hexdigest(),
                frames=sum(x["frames"] for x in notes), words=sum(planned[r["id"]][1] for r in manifest),
                short=sum(planned[r["id"]][1] <= 8 for r in manifest), excluded=dict(skipped),
                unused=len(accepted)-count, acquisition=estimate(records), recipe=RECIPE, task_sha256=TASK)


def verify(out, sessions, count):
    def read(name):
        path = out / name
        require(not path.is_symlink() and path.is_file(), "Missing training artifact")
        return path.read_bytes()
    manifest = json.loads(read("manifest.json"))
    require(len(manifest) == count and read("SOURCE.txt") == SOURCE.encode(), "Wrong training set or credit")
    summary = summarize(out, sessions, manifest, json.loads(read("inventory.json")))
    require(read("summary.json") == encode(summary), "Changed dataset summary")
    return summary


def publish(out, sessions, count, kept, reports):
    require(not out.exists() and not out.is_symlink(), "Use a new output directory")
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        root = Path(tmp) / "ready"
        root.mkdir()
        manifest = []
        for path, row, _ in kept[:count]:
            require(path.is_file() and not path.is_symlink(), "Missing cached crop")
            os.link(path, root / path.name)
            manifest.append(row)
        summary = summarize(root, sessions, manifest, reports)
        for name, value in (("inventory", reports), ("manifest", manifest), ("summary", summary)):
            (root / (name + ".json")).write_bytes(encode(value))
        (root / "SOURCE.txt").write_text(SOURCE, encoding="utf-8")
        root.rename(out)
    return summary


def prepare(args, sessions):
    require(not args.out.exists() and not args.out.is_symlink(), "Use a new output directory")
    require(not args.cache.is_symlink(), "Linked cache")
    for var in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS"):
        os.environ[var] = "1"
    cap = args.max_mb * 1_000_000
    initial = prefix(sessions, args.count, cap)
    print("First batch", encode(estimate(initial)).decode(), flush=True)
    args.cache.mkdir(parents=True, exist_ok=True)
    task = crop_module().fetch_task(args.cache / "face_landmarker.task")
    records, kept = [], []
    with ProcessPoolExecutor(args.workers, mp_context=mp.get_context("spawn"), initializer=initialize,
                             initargs=(task,)) as pool:
        while len(kept) < args.count:
            batch = prefix(sessions[len(records):], args.count-len(kept), cap-estimate(records)["bytes"])
            jobs = [(args.cache, r) for r in batch if not session_folder(args.cache, r).exists()]
            for n in pool.map(prepare_session, jobs):
                print("Prepared silent train session", n, flush=True)
            records.extend(batch)
            kept, reports, skipped = collect(args.cache, records)
            print("Eligible", len(kept), "excluded", dict(skipped), flush=True)
    return publish(args.out, sessions, args.count, kept, reports)


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("step", choices=("plan", "estimate", "prepare", "verify"))
    cli.add_argument("--plan", type=Path, default=Path("plan.json"))
    cli.add_argument("--public", type=Path, default=Path("/tmp/ls5k"))
    cli.add_argument("--cache", type=Path, default=Path("conversation-cache"))
    cli.add_argument("--out", type=Path, default=Path("conversation"))
    cli.add_argument("--workers", type=int, choices=range(1, 7), default=3)
    cli.add_argument("--count", type=int, default=300)
    cli.add_argument("--max-mb", type=int, default=1800, help="Total ZIP payload budget in decimal MB")
    args = cli.parse_args()
    os.umask(0o077)
    if args.step == "plan":
        data = encode(build_plan(args.public / "reserve", args.public))
        require(sha256(data).hexdigest() == PLAN, "Inputs changed, refusing to replace the frozen plan")
        if not args.plan.exists():
            args.plan.parent.mkdir(parents=True, exist_ok=True)
            with args.plan.open("xb") as f:
                f.write(data)
    plan = read_plan(args.plan)
    sessions = plan["sessions"]
    if args.step == "prepare":
        result = prepare(args, sessions)
    elif args.step == "verify":
        result = verify(args.out, sessions, args.count)
    else:
        result = dict(plan_sha256=PLAN, eligible=estimate(sessions), excluded=plan["excluded"],
                      target=estimate(prefix(sessions, args.count, args.max_mb * 1_000_000)))
    print(encode(result).decode(), flush=True)


if __name__ == "__main__":
    main()
