"""Confirm a proposed update with the installed MLX reader before activation.

Only runs when a Mac candidate has already beaten the training-time baselines.
Model selection uses visual top-1 without cleanup or personal memory.
"""
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from mac_adapter import write_projection
from samples import validate_frames
from train import word_errors

APP = Path.home() / "Applications/LipSync.app/Contents/MacOS/LipSync"


def predictions(folder, weights, count, *, executable=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("LIPSYNC_")}
    env.update(LIPSYNC_BENCHMARK=str(folder), LIPSYNC_STUDY_PROJECTION=str(weights),
               LIPSYNC_PRINT_BEAMS="1")
    output = subprocess.run([executable or APP, "--study-reader"], env=env, text=True, capture_output=True,
                            timeout=120, check=True).stdout
    lines = [json.loads(line) for line in output.splitlines() if line.startswith('["')]
    if (" missing 0 " not in output or [row[0] for row in lines] != [str(i) for i in range(count)]
            or any(not 2 <= len(row) <= 5 for row in lines)):
        raise ValueError("Incomplete Mac validation")
    return [row[2] if len(row) > 2 else "" for row in lines]


def compare(samples, base_id, prior, candidate):
    if len(samples) != 6:
        raise ValueError("Expected six validation clips")
    with TemporaryDirectory(prefix="lipsync-validation-") as stage:
        folder = Path(stage)
        manifest = []
        for i, (_, frames) in enumerate(samples):
            validate_frames(frames)
            (folder/f"{i}.gray").write_bytes(frames)
            manifest.append(dict(id=str(i), reference="hidden"))
        (folder/"manifest.json").write_text(json.dumps(manifest))

        def errors(adapter):
            data = None if adapter is None else dict(base_id=base_id, weights=adapter.state_dict())
            path = write_projection(data, folder/"test.bin")
            readings = predictions(folder, path, len(samples))
            return sum(word_errors(phrase, text)
                       for (phrase, _), text in zip(samples, readings, strict=True))

        stock = errors(None)
        previous = errors(prior) if prior is not None else stock
        new = errors(candidate)
        return dict(stock=stock, previous=previous, candidate=new)
