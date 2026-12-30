"""Offline aggregate comparison. Never log words, filenames of clips, or images."""
import argparse
import json
import os
from contextlib import closing
from pathlib import Path
import sqlite3
import statistics
import time

import torch

from cleanup import words
from corrections import corrected_only
from samples import FRAME_BYTES, validate_frames
from train import word_errors

MODELS = Path(__file__).parent / "models"


def groups(folder):
    data = {"calibration_train": [], "calibration_validation": [], "corrections": []}
    for i in range(24):
        phrase, clip = (folder / f"{i:02d}.clip").read_bytes().split(b"\n", 1)
        validate_frames(clip)
        group = "calibration_validation" if i % 4 == 3 else "calibration_train"
        data[group].append((phrase.decode(), clip))
    db = folder / "corrections.sqlite3"
    if db.is_file():
        with closing(sqlite3.connect(db.resolve().as_uri()+"?mode=ro", uri=True)) as conn:
            query = f"""SELECT phrase,frames FROM feedback WHERE frames IS NOT NULL
                        AND {corrected_only(conn)} ORDER BY rowid DESC LIMIT 96"""
            for phrase, clip in conn.execute(query):
                validate_frames(clip)
                data["corrections"].append((phrase, clip))
    return data


def measure(samples, predict):
    errors = oracle = count = exact = misses = exact3 = 0
    times = []
    for text, clip in samples:
        start = time.perf_counter()
        guesses = predict(clip)[:3]
        times.append(time.perf_counter()-start)
        if not guesses:
            misses += 1
            guesses = [""]
        distances = [word_errors(text, h) for h in guesses]
        errors += distances[0]
        oracle += min(distances)
        count += len(words(text))
        exact += distances[0] == 0
        exact3 += min(distances) == 0
    return dict(clips=len(samples), words=count, errors=errors, oracle3=oracle, exact=exact, exact3=exact3, empty=misses,
                duration_s=round(sum(len(c) for _, c in samples)/FRAME_BYTES/25, 2),
                median_ms=round(statistics.median(times)*1000))


def make_predictor(model, folder):
    if model.startswith("flare-"):
        from flare_eval import Flare
        reader = Flare(model.removeprefix("flare-"))
        return lambda clip: reader.hypotheses(clip, beam=6)
    from avsr import Recognizer
    os.environ["LIPSYNC_MODEL"] = str(MODELS / "vsr_trlrs2lrs3vox2avsp_base.pth")
    os.environ["LIPSYNC_DATA"] = str(folder.parent)
    reader = Recognizer(training=True)
    adapter = reader.adapter_for(folder.name) if model == "personal" else None
    if model == "personal" and adapter is None:
        raise ValueError("Missing personal adapter.")
    return lambda clip: reader.hypotheses(reader.features(clip), adapter)


@torch.inference_mode()
def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models", nargs="+", choices=["stock", "personal", "flare-base", "flare-large"])
    parser.add_argument("--folder", type=Path, default=Path.home() / "Library/Application Support/LipSync/Learning/parker")
    parser.add_argument("--threads", type=int, default=4)
    parser.add_argument("--corrections-only", action="store_true")
    args = parser.parse_args()
    torch.set_num_threads(args.threads)
    dataset = groups(args.folder)
    # Every reader in the run sees the same snapshot, even if a correction
    # arrives while the comparison is running.
    for name in args.models:
        predict = make_predictor(name, args.folder)
        predict(dataset["calibration_train"][0][1])
        for group, samples in dataset.items():
            if samples and (not args.corrections_only or group == "corrections"):
                print(json.dumps(dict(model=name, group=group, **measure(samples, predict))), flush=True)
        del predict


if __name__ == "__main__":
    main()
