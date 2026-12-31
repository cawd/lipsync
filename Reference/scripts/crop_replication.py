"""Replicate native against landmark-smoothed crops on public SoniSpeech video.

    server/.venv/bin/python scripts/crop_replication.py WORK_DIR prepare
    server/.venv/bin/python scripts/crop_replication.py WORK_DIR score

prepare needs Swift tools, about 900 MB of traffic and 100 MB of free space at
a time. It downloads one session, crops it at low priority and deletes it.
score copies the installed LipSync.app into WORK_DIR and runs its Core ML and
MLX reader with the stock projection. Both steps resume. Neither opens the
camera, the learning archive or any personal clip. Use WORK_DIR outside Git.

SoniSpeech, Zhang et al. 2026, https://doi.org/10.7298/xjjr-9m85, CC BY-NC 4.0.
"""
import argparse
from collections import defaultdict
import hashlib
import io
import itertools
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "server"))
APP = Path.home() / "Applications/LipSync.app"
STOCK = ROOT / "server/models/vsr_trlrs2lrs3vox2avsp_base.pth"

# Fixed before any score was read. Sessions 1 and 6 produced the first result.
# Sessions 5, 8 and 11 were used by earlier studies. These are the next six.
SESSIONS = (2, 3, 4, 7, 9, 10)
SILENT = tuple(i * 50 // 20 for i in range(20))  # positions within each 50-prompt session
ALOUD = SILENT[::2]
CROPS = ("native", "smoothed")
SOURCES = ("scripts/crop_replication.swift", "LipSyncApp/Capture/MouthCropper.swift",
           "LipSyncApp/Timeline/FrameTimeline.swift")
RULE = ("Adopt if silent errors fall in at least 4 of 6 sessions, the session-bootstrap 95% interval "
        "for the silent change is below zero, and aloud error rises by no more than 1 point.")

BITSTREAMS = """e90a3bf5-9f23-496d-8ab5-38badebf1392 5d7032fb-be4c-4410-ad65-dd86c5859186
9e34cdd0-2863-403c-a191-961dde1f0c7b 3672ed72-2445-46c5-be2d-fb61ef8bd548
c82eb8d5-df79-4452-8ddd-f42e18c24aab 12ee7fd8-ad28-42dc-a1df-e09622e86797
03af8e1a-7a34-4a86-9223-fc9c1868cdf4 c69ba806-d68d-469c-bec7-fdd394ca218f
9b5499c0-a6a3-45a4-b430-336651db7f84""".split()


class Remote(io.RawIOBase):
    """Seekable HTTP range reader, enough for zipfile to open an 8 GB archive."""
    def __init__(self, bitstream):
        self.url = f"https://ecommons.cornell.edu/server/api/core/bitstreams/{bitstream}/content"
        self.position = 0
        with self.get(0, 0) as reply:
            self.size = int(reply.headers["Content-Range"].split("/")[1])

    def get(self, first, last):
        reply = urllib.request.urlopen(
            urllib.request.Request(self.url, headers={"Range": f"bytes={first}-{last}"}), timeout=120)
        if reply.status != 206:
            raise OSError("Server ignored the byte range")
        return reply

    def seekable(self): return True
    def readable(self): return True
    def tell(self): return self.position

    def seek(self, offset, whence=0):
        self.position = offset + (0, self.position, getattr(self, "size", 0))[whence]
        return self.position

    def read(self, count=-1):
        count = self.size - self.position if count < 0 else min(count, self.size - self.position)
        if count <= 0:
            return b""
        with self.get(self.position, self.position + count - 1) as reply:
            data = reply.read()
        self.position += len(data)
        return data


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def member(mode, session, name):
    return f"SoniSpeech_{mode}_eval/session_{session:03d}/{name}"


def catalog(work):
    path = work / "catalog.json"
    if not path.exists():
        found = {}
        for bitstream in BITSTREAMS:
            with zipfile.ZipFile(Remote(bitstream)) as archive:
                found.update({n: bitstream for n in archive.namelist() if "_eval/" in n and n.endswith(".mp4")})
        path.write_text(json.dumps(found))
    return json.loads(path.read_text())


def prepare(work):
    for crop in CROPS:
        (work / crop).mkdir(parents=True, exist_ok=True)
    tool = work / "extract"
    if not tool.exists():
        # Compile copies, so the recorded digests describe what actually ran.
        sources = work / "sources"
        sources.mkdir(exist_ok=True)
        for source in SOURCES:
            shutil.copyfile(ROOT / source, sources / Path(source).name)
        subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", "-swift-version", "5",
                        "-target", "arm64-apple-macos15.0", *(sources / Path(s).name for s in SOURCES), "-o", tool],
                       check=True)
    index = catalog(work)
    # Alternate modes so an interrupted run still contains complete sessions.
    for session, (mode, picks) in itertools.product(SESSIONS, (("silent", SILENT), ("voiced", ALOUD))):
        labels = work / f"{mode}-{session:02d}.json"
        if labels.exists():
            continue
        with zipfile.ZipFile(Remote(index[member(mode, session, "video.mp4")])) as archive:
            entries = list(json.loads(archive.read(member(mode, session, "transcript.json"))).items())
            if len(entries) != 50:
                raise ValueError("Unexpected session length")
            cues = [dict(id=f"{mode}_{entries[i][0]}", session=session, mode=mode, start=entries[i][1]["start"],
                         end=entries[i][1]["end"], reference=entries[i][1]["transcript"]) for i in picks]
            video = work / "session.mp4"
            with archive.open(member(mode, session, "video.mp4")) as source, video.open("wb") as target:
                shutil.copyfileobj(source, target, 1 << 24)
        # The extractor sees IDs and times, never the transcript.
        timing = work / "cues.json"
        timing.write_text(json.dumps([{k: c[k] for k in ("id", "start", "end")} for c in cues]))
        result = subprocess.run(["nice", "-n", "15", tool, video, timing, work], check=True,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        reports = {r["id"]: r for r in map(json.loads, result.stdout.splitlines())}
        if reports.keys() != {c["id"] for c in cues}:
            raise ValueError("Incomplete extraction")
        video.unlink()
        labels.write_text(json.dumps([dict(**c, extraction=reports[c["id"]]) for c in cues]))
        print(mode, session, "failed", sum("error" in r for r in reports.values()), flush=True)


def word_counts(reference, hypothesis):
    from cleanup import words
    from train import word_errors
    return word_errors(reference, hypothesis), len(words(reference))


def score(work):
    from mac_adapter import write_projection
    os.environ["LIPSYNC_MODEL"] = str(STOCK)
    app = work / "LipSync.app"
    if not app.exists():
        shutil.copytree(APP, app, symlinks=True)
    executable = app / "Contents/MacOS/LipSync"
    stock = work / "stock.bin"
    if not stock.exists():
        write_projection(None, stock)
    identity = dict(executable=digest(executable), reader=digest(app / "Contents/Resources/MacReader.safetensors"),
                    ranker=digest(app / "Contents/Resources/LipRanker.mlmodelc/weights/weight.bin"),
                    projection=digest(stock), rule=RULE,
                    sources={Path(s).name: digest(work / "sources" / Path(s).name) for s in SOURCES})
    rows = [r for path in sorted(work.glob("silent-*.json")) + sorted(work.glob("voiced-*.json"))
            for r in json.loads(path.read_text())]
    # One interleaved run per session, so load and warm-up affect both crops.
    texts = {}
    for session in sorted({r["session"] for r in rows}):
        saved = work / f"readings-{session:02d}.json"
        group = [r for r in rows if r["session"] == session]
        keys = [(crop, r["id"]) for r in group for crop in CROPS if (work / crop / (r["id"] + ".gray")).exists()]
        if not saved.exists():
            folder = work / "bench"
            shutil.rmtree(folder, ignore_errors=True)
            folder.mkdir()
            for i, (crop, key) in enumerate(keys):
                shutil.copyfile(work / crop / (key + ".gray"), folder / f"{i}.gray")
            (folder / "manifest.json").write_text(json.dumps(
                [dict(id=str(i), reference="hidden") for i in range(len(keys))]))
            env = {k: v for k, v in os.environ.items() if not k.startswith("LIPSYNC_")}
            env.update(LIPSYNC_BENCHMARK=str(folder), LIPSYNC_PRINT_BEAMS="1", LIPSYNC_STUDY_PROJECTION=str(stock))
            output = subprocess.run(["nice", "-n", "10", executable, "--study-reader"], env=env, check=True,
                                    capture_output=True, text=True, timeout=600).stdout
            lines = [json.loads(line) for line in output.splitlines() if line.startswith('["')]
            if [line[0] for line in lines] != [str(i) for i in range(len(keys))] or " missing 0 " not in output:
                raise ValueError("Incomplete reader output")
            saved.write_text(json.dumps([[*key, line[2:]] for key, line in zip(keys, lines)]))
            shutil.rmtree(folder)
        texts.update({(crop, key): beams for crop, key, beams in json.loads(saved.read_text())})
    results = []
    for r in rows:
        item = dict(id=r["id"], session=r["session"], mode=r["mode"], extraction=r["extraction"])
        for crop in CROPS:
            beams = texts.get((crop, r["id"])) or [""]  # a failed crop is a full deletion
            item[crop], item["words"] = word_counts(r["reference"], beams[0])
        results.append(item)
    report = dict(identity=identity, summary={m: summarize([x for x in results if x["mode"] == m])
                                              for m in ("silent", "voiced")}, clips=results)
    (work / "report.json").write_text(json.dumps(report, indent=1))
    print(json.dumps({k: report[k] for k in ("identity", "summary")}, indent=1))


def summarize(clips):
    sessions = defaultdict(list)
    for c in clips:
        sessions[c["session"]].append((c["native"], c["smoothed"], c["words"]))
    def totals(rows): return [sum(column) for column in zip(*rows)]
    def points(rows):
        a, b, n = totals(rows)
        return 100 * (b - a) / n
    rng, groups = random.Random(42), list(sessions.values())
    def interval(draw):
        values = sorted(draw() for _ in range(5000))
        return [round(values[125], 2), round(values[4874], 2)]
    everything = [row for g in groups for row in g]
    changes = [b - a for a, b, _ in map(totals, groups)]
    flips = [abs(sum(s * d for s, d in zip(signs, changes))) >= abs(sum(changes))
             for signs in itertools.product((1, -1), repeat=len(changes))]
    return dict(clips=len(clips), total=totals(everything), change=round(points(everything), 2),
                session_ci=interval(lambda: points([r for g in rng.choices(groups, k=len(groups)) for r in g])),
                clip_ci=interval(lambda: points([r for g in groups for r in rng.choices(g, k=len(g))])),
                sessions_better=sum(d < 0 for d in changes), sessions_worse=sum(d > 0 for d in changes),
                sign_flip_p=round(sum(flips) / len(flips), 3),
                clips_better=sum(b < a for a, b, _ in everything), clips_worse=sum(b > a for a, b, _ in everything),
                by_session={s: dict(zip((*CROPS, "words"), totals(g)), change=round(points(g), 1))
                            for s, g in sorted(sessions.items())})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("work", type=Path)
    parser.add_argument("step", choices=("prepare", "score"))
    args = parser.parse_args()
    os.umask(0o077)
    args.work = args.work.resolve()
    if args.work.is_relative_to(ROOT):
        parser.error("Use a work folder outside the repository.")
    args.work.mkdir(parents=True, exist_ok=True)
    {"prepare": prepare, "score": score}[args.step](args.work)
