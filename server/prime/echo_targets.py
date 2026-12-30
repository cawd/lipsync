"""Training-only ultrasonic motion supervision for the fixed 300 silent public cues.

From server/ with plan.json and conversation/ on the public worker:
    python -Bu prime/echo_targets.py --public-data-only inspect
    python -Bu prime/echo_targets.py --public-data-only prepare
    python -Bu prime/echo_targets.py --public-data-only verify --receipt-sha256 HEX

Only prepare fetches recordings. No WAV files, transcripts, model or held
examples are written. See docs/research/echo-targets.md before use.
"""
import argparse
from hashlib import sha256
import io
import json
import os
from pathlib import Path
import struct
import tempfile
import time
import zipfile
import zlib

import numpy as np

if __package__:
    from . import conversation_crop as crop, conversation_pack as pack
else:
    import conversation_crop as crop
    import conversation_pack as pack

require = pack.require
DATASET = "f38180cd91425693921f622aea17382bd715d5d828e1f00c45e9bae70b1bcb47"
INVENTORY = "f64235d3aadc49503ccca95c9da7c7675c9c9b664c868adb615487312dc83f4a"
REFERENCE = "9b5499c0-a6a3-45a4-b430-336651db7f84"
TRANSMITTERS = {
    "fmcw18000_b10000_l500_100k.wav": "49a1e3438a8d190f27f9fd53137046819682c968f01b3f60c7397a0ae1f6b764",
    "fmcw29000_b10000_l500_100k.wav": "a3e300d0d538b30606ccd407d11dc0661fb9de7335768ef7f9b6e493f05212aa",
}
FREQUENCIES = ((17500, 28500), (28500, 39500))
FS, PERIOD, DIM = 100000, 500, 32
MAX_BYTES, WAV_BYTES = 2_600_000_000, 2_589_109_424
RECIPE = "soni-echo-motion-v1"
CREDIT = """Ruidong Zhang, Jiacheng Liu, François Guimbretière, Cheng Zhang (2026).
Data from SoniSpeech: A Large-Scale Open-Vocabulary Tri-Modal Dataset for
Wearable Silent Speech Interfaces. Cornell University Library eCommons.
https://doi.org/10.7298/xjjr-9m85
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
Noncommercial research only. SoniSpeech_silent_train and bundled echo_profiles
reference algorithm and transmitter signals. Changes: FFT implementation,
training cue selection, motion magnitude pooling at video frame times,
session calibration and training-only PCA. No source audio included.
"""


def fingerprint(data):
    return sha256(data).hexdigest()


def checked(path, digest, limit):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= limit, "Invalid artifact")
    data = path.read_bytes()
    require(fingerprint(data) == digest, f"Fingerprint mismatch: {path.name}")
    return data


def cohort(conversation, plan):
    """Verify the ordered source, including the actual grayscale bytes and crop recipe."""
    sessions = pack.prefix(pack.read_plan(plan)["sessions"], 300, 1_800_000_000)
    require(len(sessions) == 21 and not conversation.is_symlink(), "Unexpected conversation inputs")
    inventory = json.loads(checked(conversation / "inventory.json", INVENTORY, 256000))
    summary = pack.verify(conversation, sessions, 300)
    require(summary["dataset_sha256"] == DATASET and summary["frames"] == 25104 and
            (crop.TASK_SHA, crop.RECIPE) == (pack.TASK, pack.RECIPE), "Incorrect training cohort")
    cues = []
    for record, notes in zip(sessions, inventory, strict=True):
        for pick, row in zip(record["picks"], notes["rows"], strict=True):
            if "excluded" in row or len(cues) == 300:
                continue
            first, stop = [(ms*30 + 999)//1000 for ms in pick[2:4]]
            count = row["source_frames"]
            require(stop - first - count in (0, 1), "Unexpected source duration")
            # Retain the PTS of the very first 30 Hz image in each 25 Hz
            # slot, as in conversation_crop. No interpolation of frame counts.
            ticks = np.arange(first, first+count)
            selected = ticks[crop.timeline(ticks/30)]
            require(len(selected) == row["frames"], "Frame time mismatch")
            cues.append(dict(id=row["id"], session=record["session"], ticks=selected,
                             start=pick[2]*100, end=pick[3]*100, sha256=row["sha256"]))
    require(len(cues) == len({c["id"] for c in cues}) == 300
            and len({c["session"] for c in cues}) == 21, "Incorrect retained cues")
    return sessions, cues


def fetch(uid, total, start, size):
    """Strict HTTPS 206 ranges, bounded length, memory only."""
    with pack.response(uid, total, start, size) as stream:
        data = stream.read(size + 1)
        require(len(data) == size, "Truncated or oversized range")
        return data


def pcm(data, channels):
    header = struct.unpack_from("<4sI4s4sIHHIIHH4sI", data)
    require(header == (b"RIFF", len(data)-8, b"WAVE", b"fmt ", 16, 1, channels, FS,
                       FS*channels*2, channels*2, 16, b"data", len(data)-44)
            and (len(data)-44) % (channels*2) == 0, "Unexpected PCM format")
    return np.frombuffer(data, dtype="<i2", offset=44).reshape(-1, channels)


def sources(sessions):
    """Open only pinned ZIP directories and the two transmitter waveforms."""
    if __package__:
        from . import session_reserve as catalog
    else:
        import session_reserve as catalog
    tails = {uid: fetch(uid, total, total-24576, 24576) for uid, total in sorted(catalog.ARCHIVES.items())}
    require(fingerprint(b"".join(sha256(v).digest() for v in tails.values())) == catalog.TAILS,
            "Archive directory mismatch")
    entries = {}
    for r in sessions:
        uid, n = r["uid"], r["session"]
        require(catalog.ARCHIVES[uid] == r["total"] and n < 141, "Invalid source session")
        with zipfile.ZipFile(catalog.Tail(tails[uid], r["total"])) as archive:
            file = archive.getinfo(f"SoniSpeech_silent_train/session_{n:03}/audio.wav")
            require(file.flag_bits == file.compress_type == 0 and file.compress_size == file.file_size
                    and 44 < file.file_size < 140_000_000, "Expected stored WAV")
            entries[n] = file
    total = catalog.ARCHIVES[REFERENCE]
    tail = fetch(REFERENCE, total, total-33000, 33000)
    signals = []
    with zipfile.ZipFile(catalog.Tail(tail, total)) as archive:
        for name, digest in TRANSMITTERS.items():
            data = archive.read("echo_profiles/tx_signals/" + name)
            require(fingerprint(data) == digest and len(data) == 1044, "Incorrect transmitter")
            signals.append(pcm(data, 1)[:, 0].astype(np.float64) / 32768)
    size = sum(f.file_size for f in entries.values())
    budget = size + sum(58 + len(f.filename) for f in entries.values()) + 33000 + len(tails)*24576
    require(len(entries) == 21 and size == WAV_BYTES and budget <= MAX_BYTES, "Wrong archive byte budget")
    return entries, signals, budget


def recording(record, info):
    name = f"SoniSpeech_silent_train/session_{record['session']:03}/audio.wav"
    require(info.filename == name, "Unexpected member")
    size = 58 + len(name) + info.file_size
    step = 96 * 1024**2
    raw = bytearray()
    for start in range(0, size, step):
        raw.extend(fetch(record["uid"], record["total"], info.header_offset + start, min(size-start, step)))
    pack.header(io.BytesIO(raw[:58+len(name)]), name.encode(), info.file_size, info.CRC)
    wav = memoryview(raw)[58+len(name):]
    require(len(wav) == info.file_size and zlib.crc32(wav) == info.CRC, "Wrong WAV CRC")
    data = pcm(wav, 2)
    require(not np.array_equal(data[:, 0], data[:, 1]), "Duplicated sensor channel")
    return data, fingerprint(wav)


def phase_energy(x, tx, block=500000):
    """Absolute correlations at all candidate starts, as in the Cornell reference.

    Block overlap contributes the next 499 samples to the current block.
    There is zero extension only at the end of the reference prefix.
    """
    from scipy.signal import oaconvolve
    n = min(len(x) // 2000 * 2000, 50_000_000)
    require(n and block % PERIOD == 0 and len(tx) == PERIOD, "Invalid phase inputs")
    energy = np.zeros(PERIOD)
    for start in range(0, n, block):
        stop = min(start + block, n)
        signal = x[start:min(stop + PERIOD - 1, n)]
        missing = stop - start + PERIOD - 1 - len(signal)
        if missing:
            signal = np.pad(signal, (0, missing))
        corr = oaconvolve(signal, tx[::-1], mode="valid")
        energy += np.abs(corr).reshape(-1, PERIOD).sum(axis=0)
    return energy


def filter_session(samples, signals):
    from scipy.signal import butter, lfilter
    filtered = []
    energy = np.zeros(PERIOD)
    for tx, limits in zip(signals, FREQUENCIES, strict=True):
        b, a = butter(5, limits, btype="bandpass", fs=FS)
        for channel in samples.T:
            x = lfilter(b, a, channel / 32768.)
            energy += phase_energy(x, tx)
            filtered.append((x, tx))
    require(np.isfinite(energy).all() and energy.max() > 0, "Missing transmitter energy")
    return filtered, (int(np.argmax(energy)) + PERIOD//2) % PERIOD


def profiles(frames, tx):
    """Nonnegative lags of independent 500-sample linear correlations."""
    from scipy.fft import rfft, irfft
    values = irfft(rfft(frames, 1000) * rfft(tx[::-1], 1000), 1000)
    return values[:, 499:999]


def frame_windows(cue, phase, sample_count):
    """Each difference uses two whole periods strictly within its own cue."""
    start = (cue["start"] - phase + PERIOD-1)//PERIOD
    stop = (min(cue["end"], sample_count) - phase)//PERIOD
    require(stop >= start+2 and cue["end"] <= sample_count+100, "Incomplete sensor coverage")
    # Adjacent-period difference is centered on the shared boundary. Keep
    # exact 1/30 s source times as integers by scaling both sides by 30.
    centers = (phase + np.arange(start+1, stop)*PERIOD)*30
    times = cue["ticks"]*FS
    left = np.searchsorted(centers, times-2000*30)
    right = np.searchsorted(centers, times+2000*30)
    require((right > left).all(), "Missing frame supervision")
    return slice(phase + start*PERIOD, phase + stop*PERIOD), left, right


def motion(filtered, phase, cue):
    segment, left, right = frame_windows(cue, phase, len(filtered[0][0]))
    output = []
    for x, tx in filtered:
        values = profiles(x[segment].reshape(-1, PERIOD), tx)
        # Signed difference of magnitudes, not magnitude of a signed
        # correlation difference. Pool absolute activity to avoid cancellation.
        differential = np.diff(np.abs(values), axis=0)
        bins = np.abs(differential[:, 220:380]).reshape(len(differential), 40, 4).mean(axis=2)
        cumulative = np.pad(bins.cumsum(axis=0), ((1, 0), (0, 0)))
        output.append((cumulative[right]-cumulative[left]) / (right-left)[:, None])
    return np.stack(output, axis=1)


def calibrate(arrays):
    """Per-session path gain and stationary background removal, no text."""
    joined = np.concatenate(arrays)
    scale = np.median(joined, axis=(0, 2), keepdims=True)
    require(np.isfinite(joined).all() and np.all(scale > 0), "Missing or invalid echo path")
    compressed = np.log1p(joined / scale)
    compressed -= np.median(compressed, axis=0)
    return np.split(compressed.reshape(len(joined), -1), np.cumsum(list(map(len, arrays)))[:-1])


def reduce_rank(arrays):
    """PCA on just these training frames. Pin signs and limit noise whitening."""
    values = np.concatenate(arrays)
    values -= values.mean(axis=0)
    covariance = values.T @ values / len(values)
    eig, basis = np.linalg.eigh(covariance)
    eig, basis = eig[::-1], basis[:, ::-1][:, :DIM]
    require(np.isfinite(eig).all() and eig[DIM-1] > 0, "Insufficient motion rank")
    basis *= np.sign(basis[np.abs(basis).argmax(axis=0), np.arange(DIM)])
    targets = (values @ basis) / np.sqrt(np.maximum(eig[:DIM], eig[0] * .01))
    targets = np.ascontiguousarray(np.clip(targets, -6., 6.), dtype="<f4")
    summary = dict(dim=DIM, variance=float(eig[:DIM].sum()/eig.sum()), floor=.01, bound=6.)
    return np.split(targets, np.cumsum(list(map(len, arrays)))[:-1]), summary


def video_activity(path, cue):
    pixels = checked(path, cue["sha256"], 375*7744)
    roi = np.frombuffer(pixels, np.uint8).reshape(-1, 88, 88)[:, 24:64, 14:74].astype(float)
    roi -= roi.mean(axis=(1, 2), keepdims=True)
    speed = np.abs(np.diff(roi, axis=0)).mean(axis=(1, 2)) / np.diff(cue["ticks"])
    return (speed[:-1]+speed[1:]) / 2


SHIFTS = (-10, -5, -2, -1, 0, 1, 2, 5, 10)


def correlations(video, activity, *, shifts=SHIFTS):
    """Use identical interior camera frames for all lags. No data-dependent alignment."""
    require(len(video) == len(activity)-2 and len(activity) > 24, "Invalid alignment window")
    center = np.arange(11, len(activity)-11)
    x = video[center-1]
    x = x - x.mean()
    require(len(shifts) > 0 and max(map(abs,shifts))<=10, "Invalid clock search range")
    y = activity[center[None, :] + np.array(shifts)[:, None]]
    y -= y.mean(axis=1, keepdims=True)
    scale = np.linalg.norm(x)*np.linalg.norm(y, axis=1)
    return np.divide(y @ x, scale, out=np.zeros(len(y)), where=scale > 0)


def diagnostic(stats):
    values = np.stack(stats)
    median = np.median(values, axis=0)
    baseline = values[:, SHIFTS.index(0)]
    distant = values[:, [SHIFTS.index(i) for i in (-10, -5, 5, 10)]].mean(axis=1)
    return dict(clips=len(values), median_r={str(k): float(v) for k, v in zip(SHIFTS, median)},
                zero_beats_distant=int(np.sum(baseline > distant)),
                median_advantage=float(np.median(baseline - distant)))


def process_session(record, info, signals, cues):
    samples, digest = recording(record, info)
    filtered, phase = filter_session(samples, signals)
    features = calibrate([motion(filtered, phase, cue) for cue in cues])
    return features, dict(session=record["session"], uid=record["uid"], phase=phase, clips=len(cues),
                          bytes=info.file_size, crc32=info.CRC, wav_sha256=digest)


def identity(cue):
    return dict(id=cue["id"], session=cue["session"], frame_count=len(cue["ticks"]),
                ticks_sha256=fingerprint(cue["ticks"].astype("<i8").tobytes()), video_sha256=cue["sha256"])


def write_targets(root, cues, targets, receipt):
    require(not root.is_symlink() and not root.exists(), "Choose a fresh output")
    with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
        folder = Path(tmp) / "ready"
        folder.mkdir(mode=0o700)
        files = []
        for cue, values in zip(cues, targets, strict=True):
            path = folder / (cue["id"] + ".npy")
            np.save(path, values, allow_pickle=False)
            files.append(dict(identity(cue), sha256=fingerprint(path.read_bytes())))
        data = pack.encode(dict(receipt, recipe=RECIPE, dataset_sha256=DATASET, plan_sha256=pack.PLAN,
                                inventory_sha256=INVENTORY, transmitters=TRANSMITTERS, files=files))
        (folder / "receipt.json").write_bytes(data)
        (folder / "SOURCE.txt").write_bytes(CREDIT.encode())
        folder.rename(root)
    return fingerprint(data)


def prepare(root, conversation, plan):
    import scipy
    require(not root.is_symlink() and not root.exists() and root.parent.is_dir(), "Choose a fresh output")
    sessions, cues = cohort(conversation, plan)
    start = time.monotonic()
    entries, signals, budget = sources(sessions)
    print("Verified public ranges", budget, "bytes", flush=True)
    arrays, sources_used, checks = [], [], []
    for record in sessions:
        key = record["session"]
        selected = [c for c in cues if c["session"] == key]
        features, receipt = process_session(record, entries[key], signals, selected)
        stats = [correlations(video_activity(conversation / (cue["id"]+".gray"), cue), x.mean(axis=1))
                 for cue, x in zip(selected, features, strict=True)]
        sources_used.append(dict(receipt, alignment=diagnostic(stats)))
        checks.extend(stats)
        arrays.extend(features)
        print("Sessions", len(sources_used), "clips", len(arrays), "elapsed seconds",
              round(time.monotonic()-start, 1), flush=True)
    targets, summary = reduce_rank(arrays)
    alignment = diagnostic(checks)
    receipt = dict(sources=sources_used, bytes=budget, pca=summary, alignment=alignment,
                   numpy=np.__version__, scipy=scipy.__version__)
    digest = write_targets(root, cues, targets, receipt)
    print(json.dumps(dict(receipt_sha256=digest, alignment=alignment, pca=summary)), flush=True)


def load_targets(root, conversation, plan, receipt_sha256):
    """Offline reader. Pass the digest captured independently during preparation."""
    root = Path(root)
    require(root.is_dir() and not root.is_symlink(), "Invalid echo directory")
    receipt = json.loads(checked(root / "receipt.json", receipt_sha256, 512000))
    require((receipt["recipe"], receipt["dataset_sha256"], receipt["plan_sha256"],
             receipt["inventory_sha256"], receipt["transmitters"]) ==
            (RECIPE, DATASET, pack.PLAN, INVENTORY, TRANSMITTERS), "Unrecognized echo receipt")
    checked(root / "SOURCE.txt", fingerprint(CREDIT.encode()), 4096)
    _, cues = cohort(Path(conversation), Path(plan))
    names = {cue["id"] + ".npy" for cue in cues} | {"receipt.json", "SOURCE.txt"}
    require({p.name for p in root.iterdir()} == names, "Extra or missing target artifacts")
    result = {}
    for cue, row in zip(cues, receipt["files"], strict=True):
        require(row == dict(identity(cue), sha256=row["sha256"]), "Echo/video mismatch")
        raw = checked(root / (cue["id"]+".npy"), row["sha256"], 65536)
        array = np.load(io.BytesIO(raw), allow_pickle=False)
        require(array.shape == (len(cue["ticks"]), DIM) and array.dtype == np.dtype("<f4")
                and array.flags.c_contiguous and np.isfinite(array).all() and np.abs(array).max() <= 6.,
                "Malformed echo target")
        result[cue["id"]] = array
    return result


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("action", choices=("inspect", "prepare", "verify"))
    cli.add_argument("--conversation", type=Path, default=Path("conversation"))
    cli.add_argument("--plan", type=Path, default=Path("plan.json"))
    cli.add_argument("--output", type=Path, default=Path("echo-targets"))
    cli.add_argument("--receipt-sha256")
    args = cli.parse_args()
    os.umask(0o077)
    if args.action == "prepare":
        prepare(args.output, args.conversation, args.plan)
    elif args.action == "verify":
        require(args.receipt_sha256, "Provide the preparation receipt SHA-256")
        values = load_targets(args.output, args.conversation, args.plan, args.receipt_sha256)
        print("Verified clips", len(values), "frames", sum(map(len, values.values())))
    else:
        sessions, cues = cohort(args.conversation, args.plan)
        print("Verified sessions", len(sessions), "clips", len(cues),
              "frames", sum(len(c["ticks"]) for c in cues))


if __name__ == "__main__":
    main()
