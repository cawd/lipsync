"""Prepare fixed public TaL80 swallow controls. Offline only. Default to dev.

Run with python -B -m server.prime.rest_hold from the repository root.
See docs/research/no-speech.md for the small public rsync subset, source
terms and the limits of this control. For the separate held-out set, use
--split test with paths, prepare or verify. Download the listed test files
into raw-test/ instead of raw/. No speech videos or detector outputs needed.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import tarfile
import tempfile


DEV = "a29cb8020fcf6a684613a9640eba57a228c4a23f6ba745ab4ddf339952dd11c1"
ORIGINAL = "6f3204423af0b68cf2cfa7a4858428abfb647c4cf43a6d094211ea191e1a3480"
CROPS = "ce8da6a6097367c859d96fd63bd6d445227c02af932897c8c406849ef1d4931c"
INDEX = "a4e7f0e60b83446e674eae60fafcdbb24dc8ff45ff0855ae32aa325dcf71b1f7"
TEST = "cf26ae3d0904748f360b3c8c09ff5379b98f96f0404d437102b96d81e76bcf39"
TEST_ORIGINAL = "4978da40ac152304227fe776d106faa14a36af616874f79b5878ab73faaaff31"
TEST_CROPS = "85bdcbd8c7de00eae972289a5686354515f82cc84e93ffa0d0bed2e73c072193"
TEST_INDEX = "d84acc6582d9e23e8ef7c95da6fb4d1f27a50fa5496c9f3699501d8fd588bc02"
FRAME = 88 * 88
# Fixed before any detector run. Both edges received the same label for
# each of these two takes. All four stay in the primary edge denominator.
REVIEW = {"take_07": "uncertain", "take_08": "open"}
# Held-out review of each one-second window independently, before scoring.
TEST_OPEN = frozenset({"take_05_first", "take_06_first", "take_06_last",
                       "take_08_first", "take_10_first", "take_10_last"})
SOURCE = """TaL80, The Tongue and Lips Corpus. UltraSuite, University of Edinburgh.
Manuel Sam Ribeiro, Jennifer Sanger, Jing-Xuan Zhang, Aciel Eshky,
Alan Wrench, Korin Richmond and Steve Renals (2021).
https://ultrasuite.github.io/data/tal_corpus/
https://doi.org/10.1109/SLT48900.2021.9383619
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/
One 001_swa per speaker in the existing public development split.
Swallow task, no dictated text. Only lip video, no audio or ultrasound.
Derived 25 Hz nearest-time grayscale frames at 88x66 with 11 rows of
edge padding above and below. First and final seconds also extracted.
Closure is a visual review annotation, independent of the corpus labels.
Noncommercial public research only. Keep recordings local and out of git.
"""
TEST_SOURCE = SOURCE.replace(
    "One 001_swa per speaker in the existing public development split.",
    "First prompted swallow per speaker in the public test split. Eleven\n"
    "001_swa recordings. For take_06, 001_cal came first, followed by\n"
    "002_swa. Omit take_06 for the strict 001_swa sensitivity comparison.")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def cohort(study, split):
    """Read pinned speaker rosters. The dev path never opens test labels."""
    require(split in ("dev", "test"), "Invalid split")
    with tarfile.open(study, "r:") as archive:
        for member in archive:
            if member.name == split + "/manifest.json":
                require(member.isfile() and member.size < 100_000, f"Bad {split} entry")
                raw = archive.extractfile(member).read()
                break
        else:
            raise ValueError(f"Missing {split} manifest")
    digest, count = (DEV, 97) if split == "dev" else (TEST, 101)
    require(sha256(raw).hexdigest() == digest, f"Changed {split} manifest")
    rows = json.loads(raw)
    speakers = {r["id"].split("_")[1] for r in rows}
    require(len(rows) == count and len(speakers) == 12
            and all(re.fullmatch(r"[0-9]{2}[mf][a-z]", s) for s in speakers), "Bad split")
    if split == "test":
        require(speakers.isdisjoint(development(study)), "Overlapping dev and test speakers")
    return sorted(speakers, key=lambda s: sha256(("speaker-v1/" + s).encode()).digest())


def development(study):
    return cohort(study, "dev")


def source_stem(split, ordinal):
    # The sixth held-out speaker began with calibration. The first swallow
    # was identified from directory metadata before any pixels were opened.
    return "002_swa" if split == "test" and ordinal == 6 else "001_swa"


def sources(cache, speakers, split="dev"):
    """Check original prompt and movie identities before invoking a decoder."""
    require(split in ("dev", "test"), "Invalid split")
    combined = sha256()
    videos = []
    for ordinal, speaker in enumerate(speakers, 1):
        folder = cache / speaker
        require(folder.is_dir() and not folder.is_symlink(), "Bad source folder")
        for ext in ("txt", "mp4"):
            path = folder / (source_stem(split, ordinal) + "." + ext)
            require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 1_000_000,
                    "Missing, linked or oversized public source")
            raw = path.read_bytes()
            if ext == "txt":
                require(raw.startswith(b"[swallow]\n") or raw.startswith(b"[swallow]\r\n"),
                        "Wrong task")
            else:
                videos.append(path)
            combined.update(raw)
    require(combined.hexdigest() == (ORIGINAL if split == "dev" else TEST_ORIGINAL),
            "Changed public controls")
    return videos


def sampled_pts(pts, ticks_per_second, frame_count):
    """Map the fixed 25 Hz grid to nearest original timestamps, earlier on ties."""
    require(len(pts) >= 2 and pts[0] == 0 and pts[1] > 0 and ticks_per_second > 0
            and all(p == i * pts[1] for i, p in enumerate(pts)), "Invalid source timestamps")
    period = pts[1] * 25
    count = (pts[-1] * 25 + ticks_per_second - 1) // ticks_per_second
    require(count == frame_count and 50 <= count <= 375, "Unexpected duration")
    return [pts[(2 * i * ticks_per_second + period - 1) // (2 * period)] for i in range(count)]


def video_clock(path, count):
    import av

    with av.open(str(path)) as container:
        require(len(container.streams) == len(container.streams.video) == 1, "Expected video only")
        stream = container.streams.video[0]
        require(stream.time_base.numerator == 1 and stream.start_time == 0, "Unexpected clock")
        rate = stream.time_base.denominator
        pts = sorted(p.pts for p in container.demux(stream) if p.pts is not None)
        mapped = sampled_pts(pts, rate, count)
        require(len(pts) == stream.frames and stream.duration == pts[-1] + pts[1], "Bad packet count")
        return dict(ticks_per_second=rate, duration_ticks=stream.duration, source_pts=mapped)


def review(split, name):
    require(split in ("dev", "test"), "Invalid split")
    if split == "test":
        return "open" if name in TEST_OPEN else "closed"
    return REVIEW.get(name[:7], "closed")


def windows(key, raw, split="dev"):
    count, remainder = divmod(len(raw), FRAME)
    require(not remainder and 50 <= count <= 375, "Bad full take")
    yield "full", key, 0, count, raw
    for where, start in (("first", 0), ("last", count - 25)):
        name = key + "_" + where
        chunk = raw[start*FRAME:(start+25)*FRAME]
        yield "edges", name, start, start+25, chunk
        if review(split, name) == "closed":
            yield "closed", name, start, start+25, chunk


def verify(folder, split="dev"):
    """Check metadata, all three exact file sets and their bytes without PyAV."""
    def read(path):
        require(path.is_file() and not path.is_symlink(), "Bad replay file")
        return path.read_bytes()

    require(split in ("dev", "test"), "Invalid split")
    digest, credit = (INDEX, SOURCE) if split == "dev" else (TEST_INDEX, TEST_SOURCE)
    raw = read(folder / "index.json")
    require(sha256(raw).hexdigest() == digest, "Changed replay index")
    require(read(folder / "SOURCE.txt") == credit.encode(), "Missing or changed source notice")
    index = json.loads(raw)["clips"]
    counts = {}
    for group in ("full", "edges", "closed"):
        sub = folder / group
        expected = {r["id"] + ".gray": r for r in index if r["group"] == group}
        require(sub.is_dir() and not sub.is_symlink() and {p.name for p in sub.iterdir()} == set(expected),
                "Unexpected replay folder contents")
        for name, row in expected.items():
            data = read(sub / name)
            require(len(data) == FRAME * (row["to_frame"] - row["from_frame"])
                    and sha256(data).hexdigest() == row["sha256"], "Changed replay bytes")
        counts[group] = len(expected)
    return counts


def prepare(videos, output, split="dev"):
    from scripts.tal_scale import resample

    require(split in ("dev", "test"), "Invalid split")
    require(len(videos) == 12 and not output.exists() and not output.is_symlink(), "Expected new folder")
    clock, index, combined = {}, [], sha256()
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        folder = Path(temp) / split
        folder.mkdir()
        for group in ("full", "edges", "closed"):
            (folder / group).mkdir()
        for i, path in enumerate(videos, 1):
            key = f"take_{i:02d}"
            raw = resample(path)
            combined.update(sha256(raw).digest())
            clock[key] = video_clock(path, len(raw) // FRAME)
            for group, name, start, stop, data in windows(key, raw, split):
                (folder / group / (name + ".gray")).write_bytes(data)
                index.append(dict(group=group, id=name, take=key, from_frame=start, to_frame=stop,
                                  review=None if group == "full" else review(split, name),
                                  sha256=sha256(data).hexdigest()))
        require(combined.hexdigest() == (CROPS if split == "dev" else TEST_CROPS),
                "Changed public crops or decoder")
        report = dict(fps=25, timing=clock, clips=index)
        (folder / "index.json").write_text(json.dumps(report, indent=2) + "\n")
        (folder / "SOURCE.txt").write_text(SOURCE if split == "dev" else TEST_SOURCE)
        counts = verify(folder, split)
        folder.rename(output)
    return counts


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.add_argument("--study", type=Path, default=Path("/tmp/ls5k/cloud/study.tar"))
    cli.add_argument("--work", type=Path, default=Path("/tmp/ls5k/rest-hold"))
    cli.add_argument("--split", choices=("dev", "test"), default="dev")
    cli.add_argument("action", choices=("paths", "prepare", "verify"))
    args = cli.parse_args()
    if args.action == "paths":
        for i, alias in enumerate(cohort(args.study, args.split), 1):
            for extension in ("mp4", "txt"):
                print(f"{alias}/{source_stem(args.split, i)}.{extension}")
    elif args.action == "verify":
        print(json.dumps(verify(args.work / args.split, args.split)))
    else:
        cache = args.work / ("raw" if args.split == "dev" else "raw-test")
        videos = sources(cache, cohort(args.study, args.split), args.split)
        print(json.dumps(prepare(videos, args.work / args.split, args.split)))
