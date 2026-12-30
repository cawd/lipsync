"""Frozen visual-only USR 2.0 Huge comparison on the public silent TaL split.

From /work with the extracted public study, Python 3.11 and CUDA PyTorch 2.7:
  python -Bu prime/usr_eval.py --public-data-only --fetch
  python -Bu prime/usr_eval.py --public-data-only --split test

The first command verifies/downloads the high-resource fine-tune and units,
then runs development only. Run the second separately for regression. No
upstream Python, training, audio, prompts, base.pth or prior.pt are needed.
Primary = the prior's attention beam 6 then CTC rescore. Secondary = USR's
decoder + CTC prefix search at beam 6 (the upstream default width is 40).
Only aggregate metrics are emitted. Use --limit 8 for a development smoke run.
"""
import argparse
from collections import Counter
import hashlib
from http.client import IncompleteRead
import json
import math
import os
from pathlib import Path
import time
from urllib.request import Request, urlopen

import torch

if __package__:
    from . import usr_beam, usr_model
    from .usr2_eval import VOCAB_SHA, ft, read_inputs, visual_input, word_errors, words
else:
    import usr_beam
    import usr_model
    from usr2_eval import VOCAB_SHA, ft, read_inputs, visual_input, word_errors, words


REV = "e9e9c94e8d827efbb28e9a4b9d5d2d97a583b129"
# https://github.com/ahaliassos/usr2/blob/e9e9c94e8d827efbb28e9a4b9d5d2d97a583b129/README.md#high-resource
# Independent digest: https://github.com/Steve8323/hush-feather/blob/346121baf00ad8e6863a6c54f1cf8a7432dfb706/BASE.md
HUGE = ("https://drive.usercontent.google.com/download?id=1LzFOTYu45zCLOHGVLQt7pMGjw6jmmo9Y&export=download&confirm=t",
        7597175714, "42aef587d507aa390873b2744ffb3a306b37267fa88c803e6cb950112794d318")
VOCAB = (f"https://raw.githubusercontent.com/ahaliassos/usr2/{REV}/utils/labels/unigram1000_units.txt",
         12163, VOCAB_SHA)
# pooled_study.SPLIT, view_study.TEST and the frozen prior in docs/research/overnight.md.
SPLITS = {
    "dev": ("a34291e09199e34ab77a83762a2c0a1e9bdac1b271cef80a5fc008e813b25104", 97, 761, 435, 5),
    "test": ("6d1d9fbea187fc454ec7580862337a984485d0828e6571f0ba434b08dbd2b4eb", 101, 812, 560, 0),
}


def log(event, **data):
    print(json.dumps(dict(event=event, **data), allow_nan=False), flush=True)


def obtain(path, asset, fetch):
    url, size, expected = asset
    if path.is_symlink():
        raise ValueError("Linked USR asset")
    path = ft.public_path(path)
    if path.exists() or not fetch:
        if not path.is_file() or path.stat().st_size != size:
            raise ValueError(f"Missing or invalid {path.name}. Use --fetch to retrieve missing assets.")
        with path.open("rb") as src:
            if hashlib.file_digest(src, "sha256").hexdigest() != expected:
                raise ValueError(f"Checksum mismatch for {path.name}")
        return path

    digest = hashlib.sha256()
    with ft.atomic_writer(path) as out:
        for attempt in range(3):
            offset = out.tell()
            headers = {"Range": f"bytes={offset}-{size - 1}"} if offset else {}
            log("fetch", asset=path.name, offset=offset, bytes=size)
            try:
                with urlopen(Request(url, headers=headers), timeout=90) as src:
                    if src.status == 206:
                        if src.headers.get("Content-Range") != f"bytes {offset}-{size - 1}/{size}":
                            raise ValueError("Unexpected USR byte range")
                    elif offset or src.status != 200:
                        raise ValueError("Unexpected USR download status")
                    if src.headers.get_content_type() == "text/html":
                        raise ValueError("Received HTML instead of a public USR asset")
                    while chunk := src.read(4 * 1024 * 1024):
                        if out.tell() + len(chunk) > size:
                            raise ValueError("Oversized USR asset")
                        digest.update(chunk)
                        out.write(chunk)
            except (IncompleteRead, OSError):
                if attempt == 2:
                    raise
            if out.tell() == size:
                break
        if out.tell() != size or digest.hexdigest() != expected:
            raise ValueError(f"Incomplete download or checksum mismatch for {path.name}")
    return path


def token_list(path):
    units = [line.split() for line in path.read_text(encoding="utf-8").splitlines()]
    if len(units) != 1047 or any(int(n) != i for i, (_, n) in enumerate(units, 1)):
        raise ValueError("Unexpected USR vocabulary")
    return ["<blank>"] + [piece for piece, _ in units] + ["<eos>"]


def predict(raw, model, tokens, searches, device):
    memory = model.encoder(visual_input(raw, device))
    ctc = model.ctc_v.ctc_lo(memory[0]).log_softmax(-1)
    step = model.decoder.bind(memory)
    result = {}
    for name, search in searches.items():
        ranked = search(step, memory, ctc)
        if not ranked or not math.isfinite(ranked[0][0]):
            raise ValueError(f"No finite hypothesis from {name}")
        paths = []
        for _, ids in ranked[:3]:
            text = "".join(tokens[i] for i in ids if 0 < i < len(tokens) - 1)
            paths.append(text.replace("▁", " ").strip())
        result[name] = paths
    return result


def score(clips, decode):
    """Only verified pixel bytes cross the decoder boundary."""
    totals = {}
    started = time.monotonic()
    for i, (path, fingerprint, ref) in enumerate(clips, 1):
        raw = path.read_bytes()
        if hashlib.sha256(raw).digest() != fingerprint:
            raise ValueError("Public clip changed after verification")
        outputs = decode(raw)
        for name, paths in outputs.items():
            edits = [word_errors(ref, hyp) for hyp in paths]
            totals.setdefault(name, Counter()).update(
                clips=1, words=len(words(ref)), errors=edits[0], exact=int(edits[0] == 0),
                best3=min(edits), empty=int(not words(paths[0])))
        if i == 1 or i % 10 == 0:
            log("progress", clips=i, seconds=round(time.monotonic() - started, 2))
    return {name: dict(row, wer=row["errors"] / row["words"]) for name, row in totals.items()}


def comparison(split, result):
    _, clips, count, errors, exact = SPLITS[split]
    if (result["clips"], result["words"]) != (clips, count):
        raise ValueError("Unexpected public scoring denominators")
    change = result["errors"] - errors
    return dict(prior_errors=errors, prior_exact=exact, delta_errors=change,
                delta_wer_pp=100 * change / count, delta_exact=result["exact"] - exact)


@torch.inference_mode()
def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.add_argument("--split", choices=SPLITS, default="dev")
    cli.add_argument("--search", choices=("both", "matched", "joint"), default="both")
    cli.add_argument("--device", choices=("cpu", "cuda"), default="cuda")
    cli.add_argument("--fetch", action="store_true", help="Only download missing public assets")
    cli.add_argument("--limit", type=int, help="Development smoke test only")
    args = cli.parse_args()
    os.umask(0o077)
    if args.limit is not None and (args.split != "dev" or not 1 <= args.limit < SPLITS["dev"][1]):
        cli.error("Use --limit only for a partial development smoke run")
    if args.device == "cuda" and not torch.cuda.is_available():
        cli.error("No CUDA device")
    torch.set_num_threads(1)
    torch.backends.cuda.matmul.allow_tf32 = False
    torch.backends.cudnn.allow_tf32 = False
    searches = {"matched": usr_beam.matched, "joint": usr_beam.joint}
    if args.search != "both":
        searches = {args.search: searches[args.search]}
    clips, digest = read_inputs(Path(args.split), None)
    if (digest, len(clips)) != SPLITS[args.split][:2]:
        raise ValueError("Expected the complete frozen public TaL split")
    tokens = token_list(obtain(Path("usr-vocab.txt"), VOCAB, args.fetch))
    checkpoint = obtain(Path("usr-huge.pth"), HUGE, args.fetch)
    model = usr_model.load_verified(checkpoint, args.device)
    settings = dict(model="usr2-huge", revision=REV, sha256=HUGE[2], beam=usr_beam.WIDTH,
                    split=args.split, dataset_sha256=digest, limit=args.limit, device=args.device)
    log("ready", **settings)
    start = time.monotonic()
    results = score(clips[:args.limit], lambda raw: predict(raw, model, tokens, searches, args.device))
    for name, row in results.items():
        if args.limit is None:
            row.update(comparison(args.split, row))
        log("smoke" if args.limit else "done", **settings, search=name, primary=name == "matched",
            seconds=round(time.monotonic() - start, 2), **row)


if __name__ == "__main__":
    main()
