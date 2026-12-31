"""Measure a staged Mac adapter without modifying the active model or archive."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from eval5k import APP
from light_study import TEST_LIGHTS, relight, snapshot, ROOT
from progress import save


def compare(app, weights):
    os.environ["LIPSYNC_DATA"] = str(ROOT)
    data, _ = snapshot()
    checks = [("original", data[1], ("ambient",)), ("lighting", data[1], TEST_LIGHTS),
              ("recent", data[4], ("ambient",))]
    with tempfile.TemporaryDirectory(prefix="lipsync-candidate-") as tmp:
        for name, group, lights in checks:
            if not group:
                continue
            folder = Path(tmp) / name
            folder.mkdir(mode=0o700)
            rows = []
            for light in lights:
                for phrase, frames in group:
                    key = str(len(rows))
                    rows.append(dict(id=key, reference=phrase))
                    (folder / (key + ".gray")).write_bytes(relight(frames, light))
            save(folder / 'manifest.json', json.dumps(rows))
            for path in weights:
                env = {k:v for k,v in os.environ.items() if not k.startswith("LIPSYNC_")}
                env.update(LIPSYNC_STUDY_PROJECTION=str(path.resolve()), LIPSYNC_BENCHMARK=str(folder))
                outcome = subprocess.run([app, "--study-reader"], env=env, capture_output=True,
                                         text=True, timeout=300, check=True)
                record = next(line for line in outcome.stdout.splitlines() if line.startswith('original raw '))
                print(path.parent.name, name, record, flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=APP)
    parser.add_argument("weights", type=Path, nargs="+")
    args = parser.parse_args()
    os.umask(0o077)
    compare(args.app, args.weights)
