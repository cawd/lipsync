"""Make an encrypted, minimized archive for a single explicitly authorized run.

The destination sandbox generates the recipient certificate. No upload, speaker
identifiers, user history, full frames, audio or held-out examples in this tool.
"""
import argparse
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from batch_study import validate_split
from light_study import ROOT, snapshot
from train import _phrase_key


def archive(training, reserved, recent):
    validate_split(training, reserved, recent[:2])
    # Additional messages may arrive while the app is running. Never add them.
    known = {_phrase_key(t) for t, _ in training + reserved}
    videos = {v for _, v in training + reserved}
    if any(_phrase_key(t) in known or v in videos for t, v in recent[2:]):
        raise ValueError("Overlap with later feedback")
    calibration = [_phrase_key(text) for text, _ in training[:18]]
    if len(set(calibration)) != 18 or set(calibration).intersection(
            _phrase_key(text) for text, _ in training[18:]):
        raise ValueError("A correction duplicates a cross-validation phrase")
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w") as package:
        def put(name, data):
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            entry.mode = 0o600
            package.addfile(entry, io.BytesIO(data))

        for i, (_, pixels) in enumerate(training):
            put(f"{i}.gray", pixels)
        put("targets.json", json.dumps([t for t, _ in training]).encode())
    return buffer.getvalue()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--recipient", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--authorized-personal-study", required=True, action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    os.environ["LIPSYNC_DATA"] = str(ROOT)
    (base, reserved, _, _, recent), corrections = snapshot()
    data = archive(base + corrections, reserved, recent)
    with args.output.open("xb") as stream:
        subprocess.run(["openssl", "cms", "-encrypt", "-binary", "-aes-256-cbc", "-outform",
                        "DER", str(args.recipient)], input=data, stdout=stream, check=True)


if __name__ == "__main__":
    main()
