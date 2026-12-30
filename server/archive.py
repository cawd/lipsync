"""Keep complete local calibration sets independently of a LipSync checkout."""

import argparse
import hashlib
import json
import os
from datetime import datetime
from pathlib import Path
from tempfile import TemporaryDirectory

from samples import SAMPLE_COUNT, speaker_dir, validate_frames

ROOT = Path.home() / "Library/Application Support/LipSync/Calibration"


def read_set(folder):
    """Read each slot once so verification applies to the exact bytes we copy."""
    records = {f"{i:02}.clip": (folder / f"{i:02}.clip").read_bytes() for i in range(SAMPLE_COUNT)}
    labels = []
    for data in records.values():
        label, frames = data.split(b"\n", 1)
        validate_frames(frames)
        labels.append(label.decode())
    if labels != json.loads(Path(__file__).with_name("prompts.json").read_text()):
        raise ValueError("This set does not match the current 24 prompts.")
    return records


def manifest(records):
    return "".join(f"{hashlib.sha256(data).hexdigest()}  parker/{name}\n"
                   for name, data in records.items())


def copy_set(records, destination, backup=False):
    destination.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    if destination.exists():
        raise FileExistsError(f"Refusing to replace {destination}")
    with TemporaryDirectory(dir=destination.parent) as temp:
        staging = Path(temp)
        clips = staging / "parker" if backup else staging
        clips.mkdir(exist_ok=True, mode=0o700)
        for name, data in records.items():
            with (clips / name).open("xb") as output:
                os.fchmod(output.fileno(), 0o600)
                output.write(data)
        if read_set(clips) != records:
            raise OSError("Copied calibration data failed verification.")
        if backup:
            (staging / "SHA256SUMS").write_text(manifest(records))
        staging.rename(destination)


def verified(snapshot):
    records = read_set(snapshot / "parker")
    if (snapshot / "SHA256SUMS").read_text() != manifest(records):
        raise ValueError("Calibration checksum mismatch. No files restored.")
    return records


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["save", "verify", "restore"])
    parser.add_argument("snapshot", type=Path, nargs="?")
    args = parser.parse_args()
    if args.command != "save" and args.snapshot is None:
        parser.error("Specify the snapshot directory.")
    snapshot = args.snapshot or ROOT / datetime.now().strftime("%Y-%m-%d_%H%M%S")
    active = speaker_dir("parker")
    try:
        if args.command == "save":
            copy_set(read_set(active), snapshot, backup=True)
        records = verified(snapshot)
        print(f"Verified {len(records)} calibration clips in {snapshot}")
        if args.command == "restore":
            copy_set(records, active)
            print(f"Restored to {active}")
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
