"""Private diagnostic for underexposed holds. Nothing is installed or uploaded."""
import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from light_study import ROOT, snapshot
from native_gate import predictions
from train import word_errors, words


def brighten(data, policy):
    x = np.frombuffer(data, np.uint8)
    mean = x.mean()
    if policy == "original" or mean >= 100:
        return data
    ramp = np.arange(256, dtype=np.float32)
    if policy == "offset":
        ramp += min(52, 107 - mean)
    elif policy == "gamma":
        ramp = 255 * (ramp / 255) ** 0.72
    elif policy == "gain":
        ramp *= min(1.65, 107 / max(1, mean))
    else:
        raise ValueError("Unknown transform")
    return np.clip(np.rint(ramp), 0, 255).astype(np.uint8)[x].tobytes()


def main():
    os.environ["LIPSYNC_DATA"] = str(ROOT)
    os.umask(0o077)
    (_, _, _, _, later), _ = snapshot()
    projection = Path(__file__).resolve().parents[1] / "data/eval5k/personal.bin"
    with TemporaryDirectory() as work:
        folder = Path(work)
        policies = ["original", "offset", "gamma", "gain"]
        ids = []
        for policy in policies:
            for _, data in later:
                key = str(len(ids))
                (folder / (key + ".gray")).write_bytes(brighten(data, policy))
                ids.append(dict(id=key, reference="hidden"))
        (folder / "manifest.json").write_text(json.dumps(ids))
        lines = iter(predictions(folder, projection, len(ids)))
        for policy in policies:
            errors = [word_errors(t, next(lines)) for t, _ in later]
            print(policy, sum(errors), "of", sum(len(words(t)) for t, _ in later),
                  "exact", errors.count(0), "errors per clip", errors)


if __name__ == "__main__":
    main()
