"""Offline public-set greedy CTC evaluation of stock and a finetune.py run.

python -B prime/evaluate.py --public-data-only --data test --base base.pth \
    --run results --device cuda --loss

JSON lines contain aggregate scores only. Epoch zero denotes stock. This is
a screening metric, separate from final native joint-beam evaluation.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import time
from types import SimpleNamespace

import torch
from torch.nn.utils.rnn import pad_sequence

sys.path.insert(0, str(Path(__file__).resolve().parent))
import finetune as ft


def words(text):
    return re.findall(r"\w+", text.casefold())


def word_errors(reference, hypothesis):
    target = words(hypothesis)
    row = list(range(len(target) + 1))
    for i, expected in enumerate(words(reference), 1):
        previous, row = row, [i]
        for j, actual in enumerate(target):
            row.append(min(previous[j+1]+1, row[-1]+1, previous[j]+(expected != actual)))
    return row[-1]


def greedy(ids, tokens):
    previous = None
    pieces = []
    for i in ids:
        if i != previous and i and not tokens[i].startswith("<"):
            pieces.append(tokens[i])
        previous = i
    return "".join(pieces).replace("▁", " ").strip()


def cache_data(args, model):
    rows, fingerprint = ft.dataset(args, model)
    references = json.loads((args.data / "manifest.json").read_text())
    samples = sorted(zip(rows, references[:args.limit], strict=True), key=lambda pair: pair[0][0])
    batches = []
    for i in range(0, len(samples), args.batch_size):
        group = samples[i:i+args.batch_size]
        chunk = [row for row, _ in group]
        features = ft.frontend(model.video, chunk, args.device)
        batch = [(f[:row[0]], row[3].to(args.device)) for f, row in zip(features, chunk)]
        batches.append((batch, [ref["reference"] for _, ref in group]))
    return batches, fingerprint


def predict(video, batch, loss):
    if loss:
        # Reuse CTC head activations from the teacher-forced forward pass.
        top = []
        hook = video.ctc.ctc_lo.register_forward_hook(lambda m, xs, out: top.append(out.argmax(-1)))
        try:
            value = ft.joint_loss(video, batch)
        finally:
            hook.remove()
        if not torch.isfinite(value):
            raise ValueError("Nonfinite validation loss.")
        return top[0], value.item()
    features = pad_sequence([x for x, _ in batch], batch_first=True)
    sizes = torch.tensor([len(x) for x, _ in batch], device=features.device)
    valid = torch.arange(features.size(1), device=features.device)[None, :] < sizes[:, None]
    encoded = ft.encode(video, features, valid[:, None, :])
    return video.ctc.ctc_lo(encoded).argmax(-1), 0.


def score(model, batches, loss, predictions=None):
    errors = total = exact = clips = 0
    summed_loss = 0.
    for batch, references in batches:
        ids, mean_loss = predict(model.video, batch, loss)
        summed_loss += mean_loss * len(batch)
        for (features, _), ref, path in zip(batch, references, ids.cpu().tolist(), strict=True):
            prediction = greedy(path[:len(features)], model.tokens)
            if predictions is not None:
                predictions.append(prediction)
            edits = word_errors(ref, prediction)
            errors += edits
            total += len(words(ref))
            exact += int(edits == 0)
            clips += 1
    result = dict(word_errors=errors, words=total, clips=clips, exact=exact, wer=errors/total)
    if loss:
        result["teacher_forced_joint_loss"] = summed_loss / clips
    return result


@torch.inference_mode()
def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", "--confirm-licensed-nonpersonal",
                        action="store_true", required=True)
    for name in ("base", "data", "run"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--device", choices=("cpu", "cuda"), default="cuda")
    parser.add_argument("--threads", type=int, default=2)
    parser.add_argument("--limit", type=int)
    parser.add_argument("--batch-size", type=int, default=8)
    parser.add_argument("--loss", action="store_true")
    parser.add_argument("--predictions", action="store_true",
                        help="Include public predictions by ID for per-epoch Prime evaluations.")
    args = parser.parse_args()
    if min(args.threads, args.batch_size) < 1 or (args.limit is not None and args.limit < 1):
        parser.error("Expected positive counts.")
    torch.set_num_threads(args.threads)
    torch.set_num_interop_threads(1)
    args.base, args.run, args.data = (ft.public_path(p) for p in (args.base, args.run, args.data))
    if args.device == "cuda" and not torch.cuda.is_available():
        parser.error("CUDA unavailable. Pass --device cpu.")
    checkpoints = sorted((p for p in args.run.iterdir()
                          if re.fullmatch(r"(epoch|partial)-[0-9]+\.pt", p.name)),
                         key=lambda p: int(p.stem.split("-")[1]))
    if not checkpoints:
        parser.error("No checkpoints found in --run.")
    with args.base.open("rb") as f:
        base_sha = hashlib.file_digest(f, "sha256").hexdigest()
    os.environ["LIPSYNC_MODEL"] = str(args.base)
    from avsr import Recognizer
    model = Recognizer(training=True)
    model.video.to(args.device)
    batches, data_sha = cache_data(args, model)
    if args.predictions:
        manifest = json.loads((args.data/"manifest.json").read_bytes())[:args.limit]
        ordered = sorted(manifest,key=lambda r:(args.data/(r["id"]+".gray")).stat().st_size)
    def report(epoch, complete, name):
        start = time.monotonic()
        predictions = [] if args.predictions else None
        metrics = score(model, batches, args.loss, predictions)
        if predictions is not None:
            metrics["predictions"] = [dict(id=r["id"], text=p)
                                      for r,p in zip(ordered,predictions,strict=True)]
        print(json.dumps(dict(epoch=epoch, checkpoint=name, complete=complete,
                              decoder="greedy_ctc", dataset_sha256=data_sha,
                              seconds=round(time.monotonic()-start, 3), **metrics)), flush=True)

    report(0, True, "stock")
    run_keys = None
    for path in checkpoints:
        if path.is_symlink():
            raise ValueError("Expected a local checkpoint.")
        packet = torch.load(path, map_location="cpu", weights_only=True)
        if packet["base_sha256"] != base_sha or packet["dataset_sha256"] == data_sha:
            raise ValueError("Wrong base or validation set duplicates training data.")
        expected = ft.configure(model.video, SimpleNamespace(
            layers=packet["layers"], train_projection=packet["train_projection"]))
        weights = packet["weights"]
        keys = set(weights)
        if keys != set(expected) or (run_keys is not None and keys != run_keys):
            raise ValueError("Missing, unexpected or inconsistent checkpoint parameters.")
        run_keys = keys
        model.video.load_state_dict(weights, strict=False)
        report(packet["epoch"], packet["complete"], path.name)
        del packet, weights


if __name__ == "__main__":
    main()
