"""Paired, visual-only HearD int8 ONNX replay. Public, noncommercial research only.

    python -u prime/heard_eval.py --public-data-only --models /work/heard \
        --download --data /work/liptype/valid.json --json /work/results.json

Requires Python 3.11+, numpy and onnxruntime (or onnxruntime-gpu for --provider
cuda). Standalone by design so a worker needs no LipSync app files or PyTorch.
The models use identical token IDs and receive only the same 25 fps mouth crops.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import sys
from tempfile import NamedTemporaryFile
from time import perf_counter
from urllib.request import urlopen

import numpy as np

ROOT = "https://huggingface.co/eschmechel/auto-avsr-lrs3-vsr-int8-onnx/resolve"
STOCK = "9359b251b8d9b8e2d63bada99013bb92eee3b087"
TUNED = "397241eb133cae2ce692a8752eebc0f6359e936d"
WEIGHTS = "lipread_ctc.int8.onnx"
FILES = {
    "tokens.json": (TUNED, "tokens.json", 78452, "97f0f20cfebadaf51f7cdb9e7a26835fa0fbd6a956701434e899a4f9934d979c"),
    "stock.onnx": (STOCK, WEIGHTS, 203357712, "da02d72ee472eb3d7d50f7dd309bfe81973acb4cac8bb770dd86aa97872f195b"),
    "tuned.onnx": (TUNED, WEIGHTS, 203357712, "55143d51b411cda4a48cb12c8e9cc29a66bc79a8e568dcb566c8721d97c65979"),
}
WIDTH = 88
VOCAB = 5049
MAX_FRAMES = 500


def verify(stream, length, expected, output=None):
    digest, size = sha256(), 0
    while chunk := stream.read(1024 * 1024):
        size += len(chunk)
        if size > length:
            raise ValueError("Oversized release file")
        digest.update(chunk)
        if output is not None:
            output.write(chunk)
    if size != length or digest.hexdigest() != expected:
        raise ValueError("Incorrect release size or SHA-256")


def release(root, download):
    if download:
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
    for name, (revision, remote, length, digest) in FILES.items():
        path = root / name
        if path.is_symlink():
            raise ValueError("Expected regular model files")
        if path.is_file():
            with path.open("rb") as f:
                verify(f, length, digest)
        elif download:
            with urlopen(f"{ROOT}/{revision}/{remote}", timeout=180) as stream:
                with NamedTemporaryFile(dir=root) as tmp:
                    verify(stream, length, digest, tmp)
                    tmp.flush()
                    os.link(tmp.name, path)
        else:
            raise FileNotFoundError(f"Missing {name}. Supply --download to fetch the pinned public files.")
    tokens = json.loads((root / "tokens.json").read_bytes())
    if len(tokens) != VOCAB or tokens[0] != "<blank>" or tokens[-1] != "<eos>":
        raise ValueError("Wrong vocabulary")
    return tokens


def session(path, provider, threads):
    import onnxruntime as ort
    options = ort.SessionOptions()
    options.intra_op_num_threads = threads
    options.inter_op_num_threads = 1
    options.add_session_config_entry("session.intra_op.allow_spinning", "0")
    providers = ["CPUExecutionProvider"]
    if provider == "cuda":
        # MatMulInteger may still execute on the CPU with CUDA enabled.
        if "CUDAExecutionProvider" not in ort.get_available_providers():
            raise RuntimeError("CUDA requested but unavailable. Install onnxruntime-gpu or use CPU.")
        if hasattr(ort, "preload_dlls"):
            ort.preload_dlls()
        providers.insert(0, "CUDAExecutionProvider")
    engine = ort.InferenceSession(str(path), sess_options=options, providers=providers)
    if engine.get_providers()[0] != providers[0]:
        raise RuntimeError("ONNX Runtime failed to initialize the selected provider")
    engine.disable_fallback()
    return engine


def normalize(raw):
    frames, remainder = divmod(len(raw), WIDTH * WIDTH)
    if remainder or not 5 <= frames <= MAX_FRAMES:
        raise ValueError("Expected 5 to 500 complete 88x88 grayscale frames")
    video = np.frombuffer(raw, dtype=np.uint8).reshape(1, 1, frames, WIDTH, WIDTH)
    return (video.astype(np.float32) / 255.0 - 0.421) / 0.165


def decode(engine, video, tokens):
    probs, = engine.run(["log_probs"], {"video": video})
    if probs.shape != (video.shape[2], len(tokens)) or not np.isfinite(probs).all():
        raise ValueError("Invalid CTC log probabilities")
    # Blank and EOS are removed *after* collapsing adjacent repetitions.
    path = probs.argmax(axis=1)
    ids = path[np.r_[True, path[1:] != path[:-1]]]
    return "".join(tokens[i] for i in ids if 0 < i < len(tokens)-1).replace("▁", " ").strip()


def words(text):
    return re.findall(r"\w+", text.casefold())


def edits(reference, hypothesis):
    target = words(hypothesis)
    previous = list(range(len(target)+1))
    for i, expected in enumerate(words(reference), 1):
        row = [i]
        for j, actual in enumerate(target, 1):
            row.append(min(previous[j]+1, row[-1]+1, previous[j-1]+(actual != expected)))
        previous = row
    return previous[-1]


def examples(data, limit, allow_missing):
    manifest = data / "manifest.json" if data.is_dir() else data
    if manifest.is_symlink():
        raise ValueError("Expected a regular public manifest")
    rows = json.loads(manifest.read_bytes())
    if not isinstance(rows, list) or not rows or (limit is not None and not 0 < limit <= len(rows)):
        raise ValueError("Expected a nonempty manifest and a valid limit")
    ids, seen = set(), set()
    for row in rows[:limit]:
        if not isinstance(row, dict):
            raise ValueError("Malformed manifest")
        key, text = row.get("id"), row.get("reference")
        if (not isinstance(key, str) or not re.fullmatch(r"[A-Za-z0-9_.-]+", key) or key in ids
                or not isinstance(text, str) or not words(text)):
            raise ValueError("Invalid example or duplicate ID")
        ids.add(key)
        path = manifest.parent / (key + ".gray")
        if path.is_symlink():
            raise ValueError("Linked clips are excluded")
        if not path.exists() and allow_missing:
            yield key, text, None, bytes(32)
            continue
        if not path.is_file() or path.stat().st_size > MAX_FRAMES * WIDTH * WIDTH:
            raise ValueError(f"Missing or oversized clip {key}")
        raw = path.read_bytes()
        digest = sha256(raw).digest()
        if digest in seen:
            raise ValueError("Duplicate video")
        seen.add(digest)
        yield key, text, normalize(raw), digest


def compare(engines, tokens, data, *, limit=None, allow_missing=False, predictions=False):
    totals = {name: dict(word_errors=0, exact=0, seconds=0.) for name in engines}
    pairs = []
    fingerprint = sha256()
    count = missing = improved = hurt = 0
    for n, (key, ref, video, digest) in enumerate(examples(data, limit, allow_missing), 1):
        fingerprint.update(sha256(key.encode()).digest() + sha256(ref.encode()).digest() + digest)
        count += len(words(ref))
        missing += int(video is None)
        result, errors = {}, {}
        for name, engine in engines.items():
            start = perf_counter()
            result[name] = "" if video is None else decode(engine, video, tokens)
            totals[name]["seconds"] += perf_counter() - start
            errors[name] = edits(ref, result[name])
            totals[name]["word_errors"] += errors[name]
            totals[name]["exact"] += int(errors[name] == 0)
        improved += int(errors["tuned"] < errors["stock"])
        hurt += int(errors["tuned"] > errors["stock"])
        if predictions:
            pairs.append(dict(id=key, **result))
        if n % 25 == 0:
            print(json.dumps(dict(processed=n, words=count, missing=missing, models=totals)),
                  file=sys.stderr, flush=True)
    if missing == n:
        raise ValueError("No readable clips")
    for metrics in totals.values():
        metrics["wer"] = metrics["word_errors"] / count
        metrics["seconds"] = round(metrics["seconds"], 3)
    report = dict(decoder="greedy_ctc", clips=n, words=count, missing=missing,
                  dataset_sha256=fingerprint.hexdigest(), models=totals, improved=improved, hurt=hurt,
                  gain_pp=100*(totals["stock"]["word_errors"]-totals["tuned"]["word_errors"])/count)
    if predictions:
        report["predictions"] = pairs
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", action="store_true", required=True)
    parser.add_argument("--models", type=Path, required=True)
    parser.add_argument("--data", type=Path, required=True, help="Public directory or JSON manifest")
    parser.add_argument("--json", type=Path, required=True, help="New report path")
    parser.add_argument("--download", action="store_true", help="Retrieve missing public weights from Hugging Face")
    parser.add_argument("--threads", type=int, default=2)
    parser.add_argument("--provider", choices=("cpu", "cuda"), default="cpu")
    parser.add_argument("--limit", type=int)
    parser.add_argument("--allow-missing", action="store_true", help="Score absent crops as full deletions")
    parser.add_argument("--predictions", action="store_true", help="Include public hypotheses in the output file")
    args = parser.parse_args()
    os.umask(0o077)
    if args.threads <= 0 or (args.limit is not None and args.limit <= 0) or args.json.exists():
        parser.error("Expected positive counts and a new report path")
    excluded = [Path(__file__).resolve().parents[1] / "data", Path.home() / "Library/Application Support/LipSync"]
    if os.environ.get("LIPSYNC_DATA"):
        excluded.append(Path(os.environ["LIPSYNC_DATA"]))
    if any(args.data.resolve().is_relative_to(p.resolve()) for p in excluded):
        parser.error("Local LipSync recordings are excluded")
    tokens = release(args.models, args.download)
    import onnxruntime as ort
    engines = {name: session(args.models / (name+".onnx"), args.provider, args.threads)
               for name in ("stock", "tuned")}
    report = compare(engines, tokens, args.data, limit=args.limit, allow_missing=args.allow_missing,
                     predictions=args.predictions)
    report.update(stock_revision=STOCK, tuned_revision=TUNED, onnxruntime=ort.__version__,
                  numpy=np.__version__, providers={k: v.get_providers() for k, v in engines.items()},
                  threads=args.threads)
    with args.json.open("x") as out:
        json.dump(report, out, allow_nan=False)
    print(json.dumps({k: v for k, v in report.items() if k != "predictions"}), flush=True)


if __name__ == "__main__":
    main()
