"""Private, disposable cache used only under the native worker's exclusive lock."""

import hashlib
from pathlib import Path

import torch

from samples import FRAME_BYTES, SAMPLE_COUNT, atomic_writer


def _digest(*parts):
    digest = hashlib.sha256()
    for part in parts:
        data = memoryview(part).cast("B")
        digest.update(len(data).to_bytes(8, "little"))
        digest.update(data)
    return digest.digest()


def _weights(module):
    # Hash actual values, not checkpoint filenames, mtimes or just the projection.
    # Feed contiguous NumPy views to hashlib without copying the 1 GB checkpoint.
    digest = hashlib.sha256()
    for name, tensor in sorted(module.state_dict().items()):
        view = tensor.detach().contiguous().numpy()
        digest.update(_digest(name.encode(), str(view.shape).encode(), view.dtype.str.encode(), view))
    return digest.digest()


def _sample(phrase, clip):
    return _digest(phrase.encode(), clip)


def _implementation():
    from avsr import ROOT

    source = Path(__file__).resolve().parent
    files = [source / name for name in ("avsr.py", "train.py", "cleanup.py", "mac_training_cache.py")]
    files.extend(sorted((ROOT / "espnet/nets").rglob("*.py")))
    return _digest(torch.__version__.encode(), str(torch.get_num_threads()).encode(),
                   *(path.read_bytes() for path in files))


class TrainingCache:
    """Checksummed raw tensors and error counts. No pickle, transcripts or video."""

    def __init__(self, directory, model, held_out, max_corrections):
        self.directory = directory
        if self.directory.is_symlink():
            raise OSError("Refusing a redirected training cache.")
        self.limits = {".f32": SAMPLE_COUNT + max_corrections, ".wer": 3}
        self.entries = {}
        for suffix in self.limits:
            files = (p for p in directory.glob("?" * 64 + suffix)
                     if all(c in "0123456789abcdef" for c in p.stem))
            self.entries[suffix] = set(files)
        self.model = _digest(_implementation(), _weights(model.video), _digest(
            *(piece.encode() for piece in model.tokens)))
        self.test = _digest(self.model, *(_sample(*sample) for sample in held_out))
        self.used = set()
        self.pending = {}

    def _read(self, path, size):
        self.used.add(path)
        try:
            if path.is_symlink() or path.stat().st_size != 32 + size:
                return None
            with path.open("rb") as handle:
                checksum = handle.read(32)
                payload = handle.read(size + 1)
            if len(payload) == size and checksum == _digest(path.name.encode(), payload):
                return payload
        except OSError:
            pass
        return None

    def _write(self, path, payload):
        try:
            entries = self.entries[path.suffix]
            # At capacity, wait until we know which entries are stale. A new
            # candidate must not evict the prior adapter's score before use.
            if path not in entries and len(entries) >= self.limits[path.suffix]:
                self.pending[path] = payload
                return
            with atomic_writer(path) as out:
                out.write(_digest(path.name.encode(), payload))
                out.write(payload)
            entries.add(path)
        except OSError:
            pass  # A full or unavailable cache must not change the evaluation gate.

    def features(self, model, phrase, clip):
        key = _digest(self.model, _sample(phrase, clip)).hex()
        path = self.directory / (key + ".f32")
        shape = (1, len(clip) // FRAME_BYTES, 512)
        payload = self._read(path, shape[1] * 512 * 4)
        if payload is not None:
            tensor = torch.frombuffer(bytearray(payload), dtype=torch.float32).view(shape)
            if torch.isfinite(tensor).all():
                return tensor
        tensor = model.features(clip)
        if tensor.shape == shape and tensor.dtype == torch.float32 and torch.isfinite(tensor).all():
            self._write(path, tensor.detach().contiguous().numpy().tobytes())
        return tensor

    def errors(self, adapter, compute, *, fresh=False):
        key = _digest(self.test, _weights(adapter) if adapter is not None else b"stock").hex()
        path = self.directory / (key + ".wer")
        data = self._read(path, 4)
        if not fresh and data is not None:
            return int.from_bytes(data, "little")
        value = compute()
        self._write(path, value.to_bytes(4, "little"))
        return value

    def prune(self):
        # At most 24 calibration + 48 eligible corrections, and 3 scores.
        # Discard entries that no longer correspond to active clips/adapters.
        try:
            for entries in self.entries.values():
                for path in entries - self.used:
                    path.unlink(missing_ok=True)
                    entries.remove(path)
            pending, self.pending = self.pending, {}
            for path, payload in pending.items():
                self._write(path, payload)
        except OSError:
            pass
