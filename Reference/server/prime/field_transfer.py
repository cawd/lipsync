"""One-off opt-in fit of original silent enrollment, practice and prior corrections.

Prepare and evaluate on the Mac. Fit only in a private working directory, with
the original public backbone. Do not store predictions or use evaluation videos
for fitting. This experiment never modifies an installed reader.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

import torch

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent)]
TAL = "f838b06eb4db0c507729111628f88adf3b59578129add2bfe4b0631e7dda4b1a"
BASE = "fbf7cd70ff1c0e694b3030fb779dbb4570f04e4b841d62f9296c229e94878ddb"


def fingerprint(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def package(recipient, output):
    from prime.field_replay import populations
    from prime.practice import package_training
    rows, _ = populations()
    if len(rows) != 42:
        raise ValueError("Unexpected training set")
    with output.open("xb") as target:
        subprocess.run(["openssl", "cms", "-encrypt", "-binary", "-aes-256-cbc",
                        "-outform", "DER", str(recipient)], input=package_training(rows),
                       stdout=target, check=True)


def fit():
    from personal_study import Recognizer, inputs, fit as train
    from export_tuned import apply_updates, load_updates
    base, reader = Path("base.pth"), Path("tal.pt")
    if fingerprint(base) != BASE or fingerprint(reader) != TAL or Path("check").exists():
        raise ValueError("Unexpected fitting environment")
    torch.set_num_threads(1)
    torch.set_float32_matmul_precision("high")
    os.environ["LIPSYNC_MODEL"] = str(base)
    model = Recognizer(training=True)
    apply_updates(model.video, load_updates(reader, base))
    model.video.cuda()
    rows, labels = inputs(model, Path("fit"), expected=42, mirror=False)
    digest = hashlib.sha256(b"".join(hashlib.sha256(label.encode()).digest() +
                                    bytes.fromhex(fingerprint(Path(f"fit/{i}.gray")))
                                    for i, label in enumerate(labels))).hexdigest()
    if digest != Path("fit/identity").read_text():
        raise ValueError("Changed training sample")
    # Keep Quick's rank, rate and pass count. Only the training pool changes.
    updates = train(model, rows, range(42), ("field", .00125, False, (), 16))
    with Path("field.pt").open("xb") as f:
        torch.save(dict(training_sha256=digest, base_sha256=BASE, encoder_sha256=TAL,
                        matrix=updates["proj_encoder.weight"].cpu()), f)


def evaluate(packet, output):
    from prime import field_replay, practice
    from prime.local_transfer import write_reader, half_bytes
    rows, cohorts = field_replay.populations()
    data = torch.load(packet, map_location="cpu", weights_only=True)
    mat = data["matrix"]
    if (data["training_sha256"] != practice.identity(rows) or data["base_sha256"] != BASE
            or data["encoder_sha256"] != TAL or mat.shape != (768, 512) or mat.dtype != torch.float32):
        raise ValueError("Unexpected field fit")
    reader = practice.HOME/"Research/multiview3.safetensors"
    raw = reader.read_bytes()
    if hashlib.sha256(raw).hexdigest() != practice.RESEARCH_SHA:
        raise ValueError("Wrong reader")
    size = 8 + int.from_bytes(raw[:8], "little")
    span = [size+x for x in json.loads(raw[8:size])["projection.weight"]["data_offsets"]]
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        write_reader(root, raw, span, half_bytes(mat))
        result = field_replay.replay(root / "MacReader.safetensors", cohorts)
    with output.open("x") as f:
        json.dump(result, f)
    print(json.dumps(result))


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--authorized-field", action="store_true", required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--fit", action="store_true")
    mode.add_argument("--evaluate", type=Path)
    mode.add_argument("--recipient", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.fit:
        fit()
    elif args.output is None:
        parser.error("--output required")
    elif args.evaluate:
        evaluate(args.evaluate, args.output)
    else:
        package(args.recipient, args.output)
