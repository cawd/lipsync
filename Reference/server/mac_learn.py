"""Train the native Mac reader from explicitly saved clips, entirely offline.

The server's calibration, correction archive and active adapter are read-only
seeds. All further state lives under Application Support/LipSync/Learning.
"""

import fcntl
import json
import os
import sqlite3
import sys
from contextlib import closing, contextmanager, redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import UUID

from archive import read_set
from corrections import remember
from samples import FRAME_BYTES, atomic_writer, speaker_dir, validate_frames
from train import train as train_adapter
from native_gate import compare as native_check

SPEAKER = "parker"
ROOT = Path.home() / "Library/Application Support/LipSync/Learning"
MODEL = Path(__file__).resolve().parent / "models/vsr_trlrs2lrs3vox2avsp_base.pth"


def train(speaker, epochs, progress):
    return train_adapter(speaker, epochs, progress, cache_dir=speaker_dir(speaker) / "training-cache",
                         native_check=native_check)


def status(root, state, message, result=None):
    report = {"state": state, "message": message, "result": result}
    with atomic_writer(root / "status.json") as output:
        output.write(json.dumps(report).encode())
    # Reporting is optional. Generating a page must never block model publication
    # or turn a successful training run into a failed one.
    try:
        from progress import PAGE, publish
        if (root / PAGE).is_file():
            publish(root)
    except Exception:
        print("Progress page could not be refreshed.", file=sys.stderr)
    return report


@contextmanager
def workspace(root):
    """One writer. A waiting invocation also closes the final-scan/exit race."""
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (root / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        old = os.environ.get("LIPSYNC_DATA")
        os.environ["LIPSYNC_DATA"] = str(root)
        try:
            yield
        finally:
            if old is None:
                os.environ.pop("LIPSYNC_DATA", None)
            else:
                os.environ["LIPSYNC_DATA"] = old


def seed_corrections(source, target):
    # A plain file copy could miss committed rows in an open WAL.
    source_db = source / "corrections.sqlite3"
    db = target / source_db.name
    if db.exists() or not source_db.is_file():
        return
    with TemporaryDirectory(dir=target) as staging:
        path = Path(staging) / db.name
        with closing(sqlite3.connect(source_db.resolve().as_uri() + "?mode=ro", uri=True)) as src:
            with closing(sqlite3.connect(path)) as dst:
                src.backup(dst)
        path.chmod(0o600)
        path.replace(db)


def seed_calibration(source, target):
    # Never overwrite a self-contained native calibration with later Safari changes.
    marker = target / ".calibrated"
    if marker.exists():
        read_set(target)
        return True
    try:
        records = read_set(source)
    except FileNotFoundError:
        return False
    for name, data in records.items():
        with atomic_writer(target / name) as out:
            out.write(data)
    prior = source / "adapter.pt"
    if prior.is_file():
        with atomic_writer(target / prior.name) as out:
            out.write(prior.read_bytes())
    marker.touch(mode=0o600)
    return True


def pending(root):
    folder = root / "pending"
    if not folder.is_dir():
        return []
    items = []
    for item in folder.iterdir():
        if item.is_symlink() or not item.is_dir():
            continue
        try:
            if str(UUID(item.name)) != item.name.lower():
                continue
        except ValueError:
            continue
        items.append(item)
    return sorted(items, key=lambda path: (path.stat().st_mtime_ns, path.name))


def ingest(item, dirty):
    metadata, frames = item / "metadata.json", item / "frames.gray"
    for path, limit in [(metadata, 8192), (frames, FRAME_BYTES * 375)]:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > limit:
            raise ValueError("Invalid correction files.")
    entry = json.loads(metadata.read_bytes())
    if not isinstance(entry, dict) or not all(isinstance(entry.get(k), str) for k in ("original", "phrase")):
        raise ValueError("Invalid correction metadata.")
    clip = frames.read_bytes()
    validate_frames(clip)
    # A crash before the retry flag leaves the input in place. Replaying it is
    # idempotent because remember() keys examples by their exact video bytes.
    remember(SPEAKER, entry["original"], entry["phrase"], clip,
             kind=entry.get("kind", "corrected"), created_at=entry.get("createdAt"),
             session_id=entry.get("sessionID"), mode=entry.get("mode"))
    dirty.touch(mode=0o600)
    metadata.unlink()
    frames.unlink()
    if not any(item.iterdir()):
        item.rmdir()


def publish_projection(root):
    from mac_adapter import export_projection

    export_projection(SPEAKER, root / "projection.bin")


def run(root, source, *, optimize=False):
    """Each successful training pass consumes one batch, then checks for edits."""
    with workspace(root):
        target = speaker_dir(SPEAKER)
        dirty = root / ".needs-training"
        try:
            if source.resolve() == target.resolve():
                raise ValueError("Use a separate calibration seed.")
            target.mkdir(mode=0o700, exist_ok=True)
            seed_corrections(source, target)
            if optimize:
                dirty.touch(mode=0o600)
            while True:
                rejected = 0
                for item in pending(root):
                    try:
                        ingest(item, dirty)
                    except (ValueError, RecursionError):
                        # Preserve a malformed item for recovery without blocking later clips.
                        rejected += 1
                if not dirty.exists():
                    if rejected:
                        return status(root, "failed", "A correction could not be read. Record it again.")
                    report = root / "status.json"
                    if report.exists():
                        return json.loads(report.read_text())
                    return status(root, "waiting", "No corrections to learn yet.")
                if not seed_calibration(source, target):
                    return status(root, "waiting", "Clips saved. Finish the 24 calibration clips to train.")
                def progress(text):
                    status(root, "learning", text)

                progress("Preparing your saved clips")
                if optimize:
                    result = train_adapter(SPEAKER, 4, progress, cache_dir=target / "training-cache",
                                           whole_phrases=True, native_check=native_check)
                    optimize = False
                else:
                    result = train(SPEAKER, 4, progress)
                progress("Installing the selected model")
                # Stock and previous must be published too. The bundled projection
                # may already contain an older adapter.
                publish_projection(root)
                message = {
                    "new": "New personal model active.",
                    "previous": "Previous personal model retained.",
                    "stock": "Stock model retained.",
                }[result["selected"]]
                if result.get("native") and result["selected"] != "new":
                    message += " No improvement in the Mac app."
                if rejected:
                    message += " Some clips could not be read."
                report = status(root, "ready", message, result)
                dirty.unlink()
                if len(pending(root)) <= rejected:
                    return report
        except Exception:
            # Keep queued files and the retry flag. Never log transcript text or
            # replace the active projection on a failed training/export pass.
            return status(root, "failed", "Learning failed. Check the local model files and try again.")


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--optimize", action="store_true", help="Try a whole-phrase fit with no extra name slices")
    args = parser.parse_args()
    os.umask(0o077)
    os.environ.setdefault("LIPSYNC_MODEL", str(MODEL))
    try:
        with redirect_stdout(sys.stderr):
            if args.optimize:
                import torch
                torch.set_num_threads(3)
                torch.set_num_interop_threads(1)
            report = run(ROOT, speaker_dir(SPEAKER), optimize=args.optimize)
    except OSError:
        report = {"state": "failed", "message": "Cannot open the local learning folder.", "result": None}
    print(json.dumps(report), flush=True)
    sys.exit(1 if report["state"] == "failed" else 0)
