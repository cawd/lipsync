"""Prepare the silent, non-GRID portion of the CHI 2021 LipType release.

    python scripts/liptype_eval.py /work/liptype --zip /work/liptype.zip --workers 4

Download https://www.asarif.com/resources/LipType_Data.zip first. For extraction,
use the headless dependencies in melder_eval.py (no pypdf required). Add
--audit-only for a standard-library-only offline inventory. --task supplies
a local MediaPipe model. This is a research evaluation, never a training set.
"""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from hashlib import sha256
import json
import multiprocessing
import os
from pathlib import Path
import re
import zipfile

if __package__:
    from .melder_eval import TASK, TASK_SHA, crop, detector, pinned
else:
    from melder_eval import TASK, TASK_SHA, crop, detector, pinned

INDEX_SHA = "b3c9800b9fc529c105581cd848c99c051fc88156db959e6cf16e86350ae8c086"
README_SHA = "17dd8aca3ba9344d535984f05f721ffc9c8f3da05763514063409a5e2022380e"
CREDIT = """Laxmi Pandey and Ahmed Sabbir Arif, LipType (CHI 2021).
https://www.theiilab.com/pub/Pandey_CHI2021_LipType.pdf
https://www.asarif.com/resources/LipType_Data.zip
Research evaluation only. Silent videos only, no audio. MediaPipe landmarks,
88 x 88 grayscale at 25 fps. Version 7 (LRS) and version 10 (MacKenzie).
Filename Ph0..Ph29 mapped by ordinal to the README's Ph1..Ph30 within
each version. The release has no independent per-take transcription.
Failures count as empty predictions on the main manifest. The valid-only
subset is conditional on tracking. Prompts repeat across speakers, and
LRS prompts may occur in earlier pretraining. No claim of novel text.
"""
NAME = re.compile(r"LipType Dataset/P(\d+)/data/silent speech/P(\d+)_?SSpeech-ver(\d+)-_?Ph(\d{1,2})(?:_?[A-Z]+)?20\d{4}-\d{6,}(?: \d+)?\.mp4")


def parse(clips, readme):
    if sha256(readme).hexdigest() != README_SHA:
        raise ValueError("LipType README changed")
    labels = {(int(v), int(n)-1): phrase.strip().lower().replace("atmos-phere", "atmosphere")
              for v, n, phrase in re.findall(r"^P-id-SSpeech-ver(7|10)-Ph(\d+)\t(.+)$", readme.decode(), re.M)}
    if set(labels) != {(v, n) for v in (7, 10) for n in range(30)}:
        raise ValueError("Missing LipType labels")
    counts = Counter((i.file_size, i.CRC) for i in clips)
    rows = []
    for i in clips:
        match = NAME.fullmatch(i.filename)
        if not match:
            raise ValueError("Unexpected silent video name")
        folder, speaker, version, phrase = map(int, match.groups())
        if speaker != folder or version not in (1, 7, 10) or phrase not in range(30):
            raise ValueError("Unexpected recording identifiers")
        key = f"liptype_p{speaker:02}_v{version:02}_ph{phrase:02}_" + sha256(i.filename.encode()).hexdigest()[:10]
        rows.append(dict(id=key, speaker=speaker, version=version, phrase=phrase, member=i.filename,
                         copies=counts[i.file_size, i.CRC], size=i.file_size))
    if len(rows) != 4320 or len({r["id"] for r in rows}) != len(rows):
        raise ValueError("Unexpected release count or colliding IDs")
    groups = Counter((r["speaker"], r["version"], r["phrase"]) for r in rows)
    for row in rows:
        key = row["version"], row["phrase"]
        if row["version"] == 1:
            row["rejected"] = "ambiguous_grid_version"
        elif not row["size"] or row["copies"] != 1:
            row["rejected"] = "empty_or_duplicate"
        elif groups[(row["speaker"], *key)] > 3:
            row["rejected"] = "too_many_repeats"
        else:
            row["reference"] = labels[key]
    return rows


def inventory(path):
    with path.open("rb") as f:
        if f.seek(0, 2) != 3164477708:
            raise ValueError("Unexpected LipType ZIP size")
        f.seek(-1063243, 2)
        if sha256(f.read()).hexdigest() != INDEX_SHA:
            raise ValueError("LipType ZIP directory changed")
    with zipfile.ZipFile(path) as z:
        return parse([i for i in z.infolist() if i.filename.endswith(".mp4")],
                     z.read("LipType Dataset/README.txt"))


def init_worker(path, task):
    global archive, model
    import cv2
    cv2.setNumThreads(1)
    archive = zipfile.ZipFile(path)
    model = detector(task)


def extract(row):
    import av
    raw = archive.read(row["member"])
    try:
        data = crop(raw, model)
        return data, None
    except (ValueError, av.error.FFmpegError) as error:
        return None, str(error)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--zip", type=Path, required=True)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--task", type=Path)
    parser.add_argument("--audit-only", action="store_true")
    parser.add_argument("--limit", type=int, help="Small deterministic smoke test")
    args = parser.parse_args()
    os.umask(0o077)
    rows = inventory(args.zip)
    selected = sorted((r for r in rows if not r.get("rejected")), key=lambda r: r["id"].rsplit("_",1)[1])
    print(json.dumps(dict(selected=len(selected), speakers=len({r["speaker"] for r in selected}),
                          versions=Counter(r["version"] for r in selected),
                          rejected=Counter(r["rejected"] for r in rows if r.get("rejected")))), flush=True)
    if len(selected) != 867:
        raise ValueError("Unexpected eligible count")
    out = args.output
    out.mkdir(mode=0o700, parents=True, exist_ok=True)
    (out / "SOURCE.txt").write_text(CREDIT)
    if args.audit_only:
        (out / "audit.json").write_text(json.dumps(rows, indent=2))
        return
    if (out / "manifest.json").exists() or any(out.glob("*.gray")):
        raise ValueError("Use a fresh output folder")
    task = pinned(args.task, TASK, 3758596, TASK_SHA)
    selected = selected[:args.limit]
    if not selected:
        raise ValueError("Empty selection")
    by_hash = {}
    manifest, valid = [], []
    for var in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS"):
        os.environ[var] = "1"
    with ProcessPoolExecutor(max_workers=args.workers, initializer=init_worker, initargs=(args.zip, task),
                             mp_context=multiprocessing.get_context("spawn")) as pool:
        for n, (row, (data, error)) in enumerate(zip(selected, pool.map(extract, selected)), 1):
            ref = dict(id=row["id"], reference=row["reference"])
            manifest.append(ref)
            if data:
                digest = sha256(data).hexdigest()
                if digest in by_hash:
                    raise ValueError("Duplicate decoded content, stop before scoring")
                by_hash[digest] = row["id"]
                row.update(frames=len(data)//7744, sha256=digest)
                (out / (row["id"] + ".gray")).write_bytes(data)
                valid.append(ref)
            else:
                row["failure"] = error
            if n % 25 == 0 or n == len(selected):
                print(json.dumps(dict(processed=n, tracked=len(valid), total=len(selected))), flush=True)
    (out / "inventory.json").write_text(json.dumps(rows, indent=2))
    (out / "valid.json").write_text(json.dumps(valid))
    (out / "manifest.json").write_text(json.dumps(manifest))


if __name__ == "__main__":
    main()
