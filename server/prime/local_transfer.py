"""LOCAL ONLY. Personalize a public encoder without changing any active weights.

Run from server/ with the public packet, its exported six-bit reader and the
previous local LSPROJ1 projection. All outputs are sensitive and stay in a
new private folder under /tmp. Use prime/replay_tuned.py on each reader.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
from tempfile import mkdtemp

import torch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from export_tuned import BASE, SERVER, apply_updates, load_updates
from avsr import Recognizer
from batch_study import validate_split
from light_study import ROOT, snapshot
from mac_adapter import FINGERPRINT, MAGIC
from samples import atomic_writer
from train import _fits_ctc
from transfer_study import fit


def half_bytes(tensor):
    value = tensor.detach().contiguous().half()
    if not torch.isfinite(value).all():
        raise ValueError("Non-finite FP16 value.")
    return value.numpy().astype("<f2", copy=False).tobytes()


def previous_weight(path, stock):
    raw = path.read_bytes()
    reference = hashlib.sha256()
    for key, _ in FINGERPRINT:
        reference.update(half_bytes(stock[key]))
    if (len(raw) != 72 + 768 * 512 * 2 or raw[:8] != MAGIC or
            raw[8:40] != reference.digest() or raw[40:72] != hashlib.sha256(raw[72:]).digest()):
        raise ValueError("Previous projection is incompatible with the original model.")
    if not torch.isfinite(torch.frombuffer(bytearray(raw[72:]), dtype=torch.float16)).all():
        raise ValueError("Invalid previous projection.")
    return raw[72:]


def projection_range(data, video):
    size, = struct.unpack_from("<Q", data)
    tensors = json.loads(data[8:8+size])
    start = 8 + size

    def check(key, expected):
        tensor = tensors[key]
        left, right = tensor["data_offsets"]
        if (tensor["dtype"] != "F16" or tensor["shape"] != list(expected.shape)
                or data[start+left:start+right] != half_bytes(expected)):
            raise ValueError("The exported reader does not match the provided public checkpoint.")
        return start + left, start + right

    # Validate projection, bias, final norm and all 12 updated block norms.
    check("projection.bias", video.proj_encoder.bias)
    check("norm.weight", video.encoder.after_norm.weight)
    for i, block in enumerate(video.encoder.encoders):
        check(f"layers.{i}.norm_ff.weight", block.norm_ff.weight)
    return check("projection.weight", video.proj_encoder.weight)


def write_reader(folder, source, span, payload):
    left, right = span
    if len(payload) != right - left or left <= 0 or right > len(source):
        raise ValueError("Unexpected projection size.")
    path = folder / "MacReader.safetensors"
    data = memoryview(source)
    with atomic_writer(path) as output:
        output.write(data[:left])
        output.write(payload)
        output.write(data[right:])
    expected = hashlib.sha256(data[:left])
    expected.update(payload)
    expected.update(data[right:])
    with path.open("rb") as stream:
        actual = hashlib.file_digest(stream, "sha256")
    if actual.digest() != expected.digest():
        raise ValueError("Export verification failed.")
    print("Private reader", path, flush=True)
    return actual.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", required=True, type=Path)
    parser.add_argument("--reader", required=True, type=Path)
    parser.add_argument("--previous", type=Path, default=SERVER / "data/eval5k/personal.bin")
    args = parser.parse_args()
    os.umask(0o077)
    os.nice(12)
    torch.set_num_threads(2)
    torch.set_num_interop_threads(1)
    os.environ["LIPSYNC_DATA"] = str(ROOT)
    os.environ["LIPSYNC_MODEL"] = str(BASE)
    (base, reserved, _, _, recent), feedback = snapshot()
    rows = base + feedback
    validate_split(rows, reserved, recent)
    if (len(base), len(feedback)) != (18, 14):
        raise ValueError("The original personal training split is no longer available.")

    model = Recognizer(training=True)
    prior = previous_weight(args.previous, model.video.state_dict())
    weights = load_updates(args.checkpoint, BASE)
    apply_updates(model.video, weights)
    del weights
    source = args.reader.read_bytes()
    span = projection_range(source, model.video)
    root = Path(mkdtemp(prefix="lipsync-local-transfer-", dir="/tmp"))
    previous_hash = write_reader(root / "previous", source, span, prior)

    records = []
    for phrase, clip in rows:
        features = model.features(clip)
        labels = model.labels(phrase)
        if not _fits_ctc(labels, features.size(1)):
            raise ValueError("A training example cannot align.")
        records.append((labels, features))
    # Reproduce the selected whole-phrase training order, seed and optimizer.
    for epoch, adapter in fit(model, records, rate=.0015, passes=4):
        print("Training pass", epoch, "of 4", flush=True)
    with torch.no_grad():
        weight = model.video.proj_encoder.weight + adapter.up.weight @ adapter.down.weight
        fresh_hash = write_reader(root / "refit", source, span, half_bytes(weight))
    report = dict(seed=42, rank=8, lr=.0015, epochs=4, train=len(rows),
                  reserved=len(reserved), recent=len(recent), sha256=dict(
                      public=hashlib.sha256(source).hexdigest(), previous=previous_hash, refit=fresh_hash))
    with atomic_writer(root / "report.json") as output:
        output.write((json.dumps(report, indent=2, sort_keys=True) + "\n").encode())


if __name__ == "__main__":
    main()
