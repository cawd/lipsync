"""Storage shared by the calibration endpoint and offline trainer."""

import os
import re
import tempfile
from contextlib import contextmanager
from pathlib import Path

FRAME_BYTES = 88 * 88
SAMPLE_COUNT = 24
SPEAKER_PATTERN = r"^[A-Za-z0-9_-]{1,48}$"


def speaker_dir(speaker: str) -> Path:
    if not re.fullmatch(SPEAKER_PATTERN, speaker):
        raise ValueError("Use 1–48 letters, numbers, underscores or hyphens for the speaker.")
    base = Path(os.environ.get("LIPSYNC_DATA", Path(__file__).parent / "data"))
    return base / speaker


@contextmanager
def atomic_writer(path: Path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        tmp = Path(f.name)
        try:
            yield f
            f.close()
            tmp.replace(path)
        finally:
            tmp.unlink(missing_ok=True)


def validate_frames(frames: bytes):
    count, remainder = divmod(len(frames), FRAME_BYTES)
    if remainder or not 5 <= count <= 375:
        raise ValueError("Send 5–375 complete 88×88 grayscale mouth frames.")


def save_sample(speaker: str, index: int, phrase: str, frames: bytes):
    # Each slot is one atomic record. A retry replaces the same slot.
    label = " ".join(phrase.split())
    if not label or not 0 <= index < SAMPLE_COUNT:
        raise ValueError("Invalid calibration sentence.")
    with atomic_writer(speaker_dir(speaker) / f"{index:02}.clip") as out:
        out.write(label.encode() + b"\n" + frames)


def load_samples(speaker: str):
    directory = speaker_dir(speaker)
    samples = []
    for i in range(SAMPLE_COUNT):
        path = directory / f"{i:02}.clip"
        if not path.is_file():
            raise ValueError(f"Missing sentence {i+1} of {SAMPLE_COUNT}. Resume calibration in LipSync.")
        label, frames = path.read_bytes().split(b"\n", 1)
        validate_frames(frames)
        samples.append((label.decode(), frames))
    if len({s[0].casefold() for s in samples}) != SAMPLE_COUNT:
        raise ValueError("Each sentence must be unique to avoid train/test overlap.")
    return samples
