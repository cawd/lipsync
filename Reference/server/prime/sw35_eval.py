"""Offline public evaluation of Kespora Silent Whisper 3.5, visual graphs only.

From server/ with PyTorch, numpy and CPU onnxruntime:
  python -Bu prime/sw35_eval.py --public-data-only --data dev --bundle sw35 --fetch
  python -Bu prime/sw35_eval.py --public-data-only --data test --bundle sw35

Research and noncommercial use, upstream terms apply. See
https://huggingface.co/alisharjeell/SilentWhisper3.5 for provenance. Do not
treat GRID, Heard, StormHacks, Shofo or Confusable-100 as independent here.
Follows lipreader.model.Reader.read with the upstream attention decoder.
No microphone, text hints, scorer, correction memory or cloud transcription.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import sys
from tempfile import NamedTemporaryFile
from types import ModuleType
from urllib.request import urlopen

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from usr2_eval import read_inputs, score, ft

REV = "70bf93a8bbcf9ebeffc52755fa2955ef5b8c3aec"
VOCAB = "8f6470de5c30bda13b1f3fe28d9b89a022bda71a"
CODE = "24f1067f29e597f1f423ba9cff457ac090ae263a"
ENC = "sw35_encoder_ctc.int8.onnx"
DEC = "sw35_decoder_attn.int8.onnx"
BASE = f"https://huggingface.co/alisharjeell/SilentWhisper3.5/resolve/{REV}"
FILES = {
    ENC: (f"{BASE}/{ENC}", 328697338, "5f34a6b4a62e0f78b39715bd668197fda4577b6c571bcf534d1b2e65da348646"),
    DEC: (f"{BASE}/{DEC}", 92340526, "dea0c12f73329d2f07b6e3be0c63666518de1a692bcf95232a9dfbb5c55fe107"),
    "tokens.json": (f"https://huggingface.co/alisharjeell/SilentWhisper3/resolve/{VOCAB}/tokens.json",
                    78452, "97f0f20cfebadaf51f7cdb9e7a26835fa0fbd6a956701434e899a4f9934d979c"),
    "attention.py": (f"https://raw.githubusercontent.com/AliSharjeell/SilentWhisper/{CODE}/lipreader/attention.py",
                     19284, "e4ed552e547dd5668043d20333674f0ad0b988dae90a1a9f9a2bd2f8889952f8"),
}


def verify(path, size, expected):
    if path.is_symlink() or not path.is_file() or path.stat().st_size != size:
        raise ValueError(f"Missing or invalid asset {path.name}")
    with path.open("rb") as src:
        if hashlib.file_digest(src, "sha256").hexdigest() != expected:
            raise ValueError(f"Checksum mismatch for {path.name}")


def prepare(folder, fetch):
    folder.mkdir(mode=0o700, exist_ok=True)

    def obtain(name):
        url, size, expected = FILES[name]
        path = folder / name
        if path.exists() or path.is_symlink() or not fetch:
            verify(path, size, expected)
            return
        with NamedTemporaryFile(dir=folder, delete=False) as tmp:
            part = Path(tmp.name)
        try:
            with urlopen(url, timeout=120) as response, part.open("wb") as stream:
                while chunk := response.read(1024 * 1024):
                    if stream.tell() + len(chunk) > size:
                        raise ValueError(f"Oversized asset {name}")
                    stream.write(chunk)
            verify(part, size, expected)
            part.replace(path)
        finally:
            part.unlink(missing_ok=True)
    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(obtain, FILES))


def ctc_text(log_probs, tokens):
    pieces, previous = [], None
    for token in log_probs.argmax(axis=-1):
        if 1 < token < len(tokens) - 1 and token != previous:
            pieces.append(tokens[token])
        previous = token
    return "".join(pieces).replace("▁", " ").strip().lower()


def predict(raw, encoder, decoder, tokens, beam):
    x = np.frombuffer(raw, dtype=np.uint8).reshape(1, 1, -1, 88, 88)
    features, log_probs = encoder.run(["enc_feat", "log_probs"],
                                      {"video": (x.astype(np.float32) / 255 - .421) / .165})
    if features.shape != (1, x.shape[2], 768) or log_probs.shape != (x.shape[2], len(tokens)):
        raise ValueError("Unexpected visual output dimensions")
    hypotheses = decoder.decode(features, log_probs, beam_size=beam)
    return [h.text for h in hypotheses[:3]] or [ctc_text(log_probs, tokens)]


def load(folder, threads):
    import onnxruntime as ort
    # Execute only the pinned, reviewed attention module, never cached bytecode
    # or a package found via the current working directory.
    source = (folder / "attention.py").read_bytes()
    if hashlib.sha256(source).hexdigest() != FILES["attention.py"][2]:
        raise ValueError("Unexpected decoder source")
    module = ModuleType("_kespora_sw35_attention")
    sys.modules[module.__name__] = module
    exec(compile(source, "sw35/attention.py", "exec"), module.__dict__)
    tokens = json.loads((folder / "tokens.json").read_bytes())
    options = ort.SessionOptions()
    options.intra_op_num_threads = threads
    options.inter_op_num_threads = 1
    options.add_session_config_entry("session.intra_op.spin_duration_us", "1000")
    encoder = ort.InferenceSession(str(folder / ENC), sess_options=options, providers=["CPUExecutionProvider"])
    decoder = module.AttentionDecoder(tokens, folder / DEC, threads=threads)
    return encoder, decoder, tokens


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--public-data-only", required=True, action="store_true")
    p.add_argument("--data", required=True, type=Path)
    p.add_argument("--bundle", required=True, type=Path)
    p.add_argument("--fetch", action="store_true", help="Download only missing pinned public assets")
    p.add_argument("--threads", type=int, default=4)
    p.add_argument("--beam", type=int, default=4)
    p.add_argument("--limit", type=int)
    args = p.parse_args()
    if args.threads < 1 or not 1 <= args.beam <= 64:
        p.error("Use positive threads and beam width 1 to 64")
    os.umask(0o077)
    clips, digest = read_inputs(args.data, args.limit)
    folder = ft.public_path(args.bundle)
    prepare(folder, args.fetch)
    encoder, decoder, tokens = load(folder, args.threads)
    print(json.dumps(dict(event="ready", model="sw35", revision=REV, beam=args.beam,
                          clips=len(clips), dataset_sha256=digest)), flush=True)
    for record in score(clips, lambda raw: predict(raw, encoder, decoder, tokens, args.beam)):
        print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
