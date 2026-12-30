"""Offline visual encoder adaptation for explicitly authorized, nonpersonal clips.

From server/, with stock Auto-AVSR under vendor/auto_avsr or AUTO_AVSR_ROOT:
python prime/finetune.py --public-data-only --data /path/to/train --base base.pth \
    --output /tmp/run01 --device cuda --layers 10,11 --epochs 3 --batch-size 8

Each checkpoint holds replacement FP32 parameters, never an entire decoder.
Verify base_sha256 against the original file before applying packet["weights"]
to the stock visual E2E module with load_state_dict(..., strict=False).
"""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import random
import re
import sys
import time

import torch
import torch.nn.functional as F
from torch.nn.utils.rnn import pad_sequence

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER))
from samples import FRAME_BYTES, atomic_writer, validate_frames


def arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only", "--confirm-licensed-nonpersonal", action="store_true",
                        required=True, help="Confirm all clips and labels are authorized and nonpersonal.")
    parser.add_argument("--data", type=Path, required=True, help="Folder with manifest.json and ID.gray files.")
    parser.add_argument("--base", type=Path, required=True, help="Original stock video .pth.")
    parser.add_argument("--output", "--out", type=Path, required=True, help="New or empty output folder.")
    parser.add_argument("--layers", default="10,11", help="Comma-separated zero-based indices or all.")
    parser.add_argument("--train-projection", action="store_true")
    parser.add_argument("--init-public",type=Path,
                        help="Initialize all trainable weights from another public run of this architecture.")
    parser.add_argument("--init-sha256",help="Required digest of the reviewed public checkpoint.")
    parser.add_argument("--word-risk", type=float, default=0.0,
                        help="Extra expected transcript WER loss weight from epoch two.")
    parser.add_argument("--augment", action="store_true",
                        help="Cache mirrored features and mask short spans during training only.")
    parser.add_argument("--auxiliary", type=Path, help="Additional verified public training manifest directory")
    parser.add_argument("--aux-per-epoch", type=int, default=0)
    parser.add_argument("--balance-sources", action="store_true",
                        help="Give each source half of the supervised loss across a pass.")
    parser.add_argument("--shift", action="store_true", help="Shift the mirrored view by up to three pixels")
    parser.add_argument("--teacher", choices=("paired", "selfview"), help="Public paired-token study only")
    parser.add_argument("--tempo", action="store_true", help="Vary feature duration by up to 15 percent")
    parser.add_argument("--mix-style", action="store_true", help="Blend clip statistics between training examples")
    parser.add_argument("--epochs", type=int, default=3)
    parser.add_argument("--lr", type=float, default=1e-5)
    parser.add_argument("--batch-size", type=int, default=8)
    parser.add_argument("--device", choices=("cpu", "cuda"), default="cuda")
    parser.add_argument("--threads", type=int, default=2)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--limit", type=int)
    parser.add_argument("--max-seconds", type=float, default=0, help="Stop at batch boundaries. Zero disables.")
    parser.add_argument("--fp32", action="store_true", help="Disable CUDA BF16 autocast and TF32.")
    parser.add_argument("--log-every", type=int, default=5)
    args = parser.parse_args()
    if args.balance_sources and (not args.auxiliary or args.teacher or args.word_risk):
        parser.error("Source balancing requires two supervised sources and no additional losses")
    if args.auxiliary and (args.aux_per_epoch <= 0 or args.limit is not None):
        parser.error("Use complete datasets and a positive --aux-per-epoch")
    if args.aux_per_epoch and not args.auxiliary or args.shift and not args.augment:
        parser.error("Auxiliary quota or shift missing required source or augmentation")
    if (args.init_public is None) != (args.init_sha256 is None):
        parser.error("Provide --init-public and --init-sha256 together.")
    if not 0 <= args.word_risk <= 2:
        parser.error("--word-risk must be between 0 and 2")
    if args.layers == "all":
        args.layers = list(range(12))
    elif re.fullmatch(r"[0-9]+(,[0-9]+)*", args.layers):
        args.layers = sorted(set(map(int, args.layers.split(","))))
    else:
        parser.error("--layers must be all or comma-separated indices 0–11.")
    if max(args.layers) > 11 or min(args.epochs, args.batch_size, args.threads, args.log_every) < 1:
        parser.error("Invalid layer or nonpositive count.")
    if not 0 < args.lr <= 0.01 or (args.limit is not None and args.limit < 1):
        parser.error("Invalid learning rate or limit.")
    if not math.isfinite(args.max_seconds) or args.max_seconds < 0:
        parser.error("--max-seconds must be nonnegative and finite.")
    return args


def public_path(path):
    path = path.resolve()
    roots = [SERVER / "data", Path.home() / "Library/Application Support/LipSync"]
    if os.getenv("LIPSYNC_DATA"):
        roots.append(Path(os.environ["LIPSYNC_DATA"]))
    if any(path.is_relative_to(folder.resolve()) for folder in roots):
        raise ValueError("Local LipSync recordings are excluded.")
    return path


def dataset(args, recognizer):
    root = public_path(args.data)
    manifest = root / "manifest.json"
    if manifest.is_symlink():
        raise ValueError("Use a local public manifest.")
    rows = json.loads(manifest.read_text())
    if not isinstance(rows, list) or not rows:
        raise ValueError("Provide a nonempty manifest array.")
    ids, seen, entries = set(), set(), []
    digest = hashlib.sha256()
    for i, row in enumerate(rows[:args.limit]):
        if not isinstance(row, dict):
            raise ValueError(f"Invalid manifest row {i}.")
        key, text = row.get("id"), row.get("reference")
        if not isinstance(key, str) or not re.fullmatch(r"[a-zA-Z0-9_.-]+", key) or key in ids:
            raise ValueError(f"Invalid or duplicate ID at row {i}.")
        if not isinstance(text, str) or not text.strip():
            raise ValueError(f"Missing reference at row {i}.")
        ids.add(key)
        path = root / (key + ".gray")
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 375 * FRAME_BYTES:
            raise ValueError(f"Invalid video at row {i}.")
        clip = path.read_bytes()
        validate_frames(clip)
        fingerprint = hashlib.sha256(clip).digest()
        if fingerprint in seen:
            raise ValueError(f"Duplicate video at row {i}.")
        seen.add(fingerprint)
        labels = recognizer.labels(text)
        steps = len(clip) // FRAME_BYTES
        if not len(labels) or len(labels) + int((labels[1:] == labels[:-1]).sum()) > steps:
            raise ValueError(f"Reference cannot align at row {i}.")
        digest.update(fingerprint + hashlib.sha256(text.encode()).digest())
        entries.append((steps, path, fingerprint, labels))
    return entries, digest.hexdigest()


def configure(video, args):
    # Eval mode fixes dropout and batch norm statistics. Gradient tracking stays
    # enabled through the frozen teacher-forced attention decoder and CTC head.
    video.eval().requires_grad_(False)
    if len(video.encoder.encoders) != 12:
        raise ValueError("Expected the 12-block visual encoder.")
    for i in args.layers:
        video.encoder.encoders[i].requires_grad_(True)
    if len(args.layers) == 12:
        video.encoder.after_norm.requires_grad_(True)
    if args.train_projection:
        video.proj_encoder.requires_grad_(True)
    return {k: p for k, p in video.named_parameters() if p.requires_grad}


@torch.no_grad()
def initialize_public(params, path, expected, base_sha):
    source = public_path(path)
    with source.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest()!=expected:
            raise ValueError("Unexpected initialization file")
        f.seek(0)
        packet = torch.load(f, map_location="cpu", weights_only=True)
    if (not packet["complete"] or packet["base_sha256"]!=base_sha
            or not packet.get("dataset_sha256") or set(params)!=set(packet["weights"])):
        raise ValueError("Initialization requires matching public model architecture and parameters")
    for name, param in params.items():
        weight = packet["weights"][name]
        if weight.shape!=param.shape or not weight.is_floating_point() or not weight.isfinite().all():
            raise ValueError("Invalid initial parameter")
        param.copy_(weight)
    return packet["dataset_sha256"]


@torch.no_grad()
def frontend(video, batch, device, *, mirror=False, shift=False):
    pixels = []
    for count, path, sha, _ in batch:
        clip = path.read_bytes()
        if hashlib.sha256(clip).digest() != sha:
            raise ValueError("Training data changed.")
        pixels.append(torch.frombuffer(bytearray(clip), dtype=torch.uint8).view(count, 1, 88, 88))
    # Normalize before padding so the temporal convolution sees zeros at the
    # edge of every recording, as it does for an unpadded single utterance.
    x = pad_sequence(pixels, batch_first=True).to(device).float()
    x = (x / 255 - 0.421) / 0.165
    sizes = torch.tensor([b[0] for b in batch], device=device)
    valid = torch.arange(x.size(1), device=device)[None, :] < sizes[:, None]
    x.masked_fill_(~valid[:, :, None, None, None], 0.)
    if shift:
        # One translation per utterance, constant in time. Replicate edge
        # pixels without altering the temporal padding.
        shifted = []
        for sample, (_, _, sha, _) in zip(x, batch, strict=True):
            top, left = sha[0] % 7, sha[1] % 7
            shifted.append(F.pad(sample, (3,3,3,3), mode="replicate")[:, :, top:top+88, left:left+88])
        x = torch.stack(shifted)
    return video.frontend(x.flip(-1) if mirror else x)


def augmented_record(record, rng):
    """Vary viewpoint and hide up to 160 ms, without changing CTC alignment."""
    original, label, mirrored = record
    x = mirrored if rng.random() < .5 else original
    limit = min(4, len(x) // 16)
    if limit and rng.random() < .7:
        width = rng.randint(1, limit)
        start = rng.randrange(len(x) - width + 1)
        x = x.clone()
        x[start:start+width] = x.mean(0)
    return x, label


@torch.no_grad()
def transfer_views(batch, rng, *, tempo=False, mix_style=False):
    """Transform only unpadded, cached training features. Never mix labels or frame order."""
    output = []
    for index, (features, label) in enumerate(batch):
        x = features
        if mix_style and len(batch) > 1 and rng.random() < .5:
            # Apply a fraction of a different clip's mean and contrast.
            # Compute in fp32 so silent channels remain well conditioned.
            other = batch[(index + rng.randrange(1, len(batch))) % len(batch)][0]
            variance, mean = torch.var_mean(features.float(), dim=0, correction=0)
            donor_var, donor_mean = torch.var_mean(other.float(), dim=0, correction=0)
            scale = ((donor_var + 1e-5) / (variance + 1e-5)).sqrt().clamp(.5, 2.)
            weight = rng.uniform(.1, .5)
            x = ((features.float() - mean) * (1 + weight * (scale - 1))
                 + mean.lerp(donor_mean, weight)).to(features.dtype)
        if tempo and rng.random() < .65:
            # At most 2N-1 CTC frames are needed for N repeated tokens.
            # The source alignment has already been checked. Never shorten
            # an unusually dense source below its own known-valid duration.
            minimum = min(len(x), 2 * len(label) - 1)
            count = max(minimum, round(len(x) * rng.uniform(.85, 1.15)))
            if count != len(x):
                values = F.interpolate(x.T[None].float(), size=count, mode="linear", align_corners=False)
                x = values[0].T.contiguous().to(features.dtype)
        output.append((x, label))
    return output


def encode(video, features, valid):
    # ESPnet masks padded attention keys. Its convolution modules also need
    # zeros after the pointwise GLU to avoid leakage from the padded tail.
    def mask_conv(_layer, inputs):
        return (inputs[0].masked_fill(~valid, 0.),)
    hooks = [block.conv_module.depthwise_conv.register_forward_pre_hook(mask_conv)
             for block in video.encoder.encoders]
    try:
        return video.encoder(video.proj_encoder(features), valid)[0]
    finally:
        for hook in hooks:
            hook.remove()


def source_weights(primary, auxiliary):
    """Scale per clip, keeping the full pass at mean weight one.

    Using batch proportions would turn an all-voiced batch into a full
    strength update again. Compute once per corpus and keep across shuffles.
    """
    if min(primary, auxiliary) < 1:
        raise ValueError("Empty source")
    half = (primary + auxiliary) * .5
    return half / primary, half / auxiliary


def joint_loss(video, batch, *, word_risk=0., tokens=None, metrics=None, teacher=None, weights=None):
    device = batch[0][0].device
    features, labels = zip(*batch)
    x = pad_sequence(features, batch_first=True)
    lengths = torch.tensor([len(f) for f in features], device="cpu", dtype=torch.long)
    counts = torch.tensor([len(y) for y in labels], device="cpu", dtype=torch.long)
    valid = (torch.arange(x.size(1), device=device)[None, :] < lengths.to(device)[:, None])[:, None, :]
    encoded = encode(video, x, valid)
    sos = labels[0].new_tensor([video.sos])
    eos = labels[0].new_tensor([video.eos])
    inputs = pad_sequence([torch.cat([sos, y]) for y in labels], batch_first=True, padding_value=video.eos)
    expected = pad_sequence([torch.cat([y, eos]) for y in labels], batch_first=True, padding_value=video.ignore_id)
    causal = torch.ones((inputs.size(1), inputs.size(1)), dtype=torch.bool, device=device).tril()[None]
    predicted, _ = video.decoder(inputs, causal, encoded, valid)
    ctc = video.ctc.ctc_lo(encoded)
    # Match ESPnet's joint objective in FP32, avoiding the upstream scalar
    # .item() synchronization and averaging normalized losses per utterance.
    with torch.autocast(device_type=device.type, enabled=False):
        if word_risk:
            if __package__:
                from .word_risk import expected_wer
            else:
                from word_risk import expected_wer
            risk = expected_wer(ctc.float(), labels, lengths, tokens)
            if metrics is not None:
                metrics["expected_wer"] = float(risk.detach())
        ctc = F.ctc_loss(ctc.float().log_softmax(-1).transpose(0, 1).contiguous(),
                         torch.cat(labels), lengths, counts, blank=video.blank, reduction="none")
        smoothing = video.criterion.smoothing
        targets = torch.full_like(predicted, smoothing / (video.odim - 1), dtype=torch.float32)
        targets.scatter_(2, expected.clamp_min(0).unsqueeze(-1), 1 - smoothing)
        att = F.kl_div(predicted.float().log_softmax(-1), targets, reduction="none").sum(-1)
        att = att.masked_fill(expected == video.ignore_id, 0.).sum(-1)
        per_sample = (video.ctc_weight * ctc + (1 - video.ctc_weight) * att) / counts.to(device)
        if weights is not None:
            if (len(weights) != len(batch) or teacher is not None or word_risk or
                    any(not math.isfinite(w) or w <= 0 for w in weights)):
                raise ValueError("Invalid supervised weights")
            per_sample = per_sample * per_sample.new_tensor(weights)
        base = per_sample.mean()
        if teacher is not None:
            if __package__:
                from .paired_teacher import regularizer
            else:
                from paired_teacher import regularizer
            transfer = regularizer(predicted, teacher)
            if metrics is not None:
                metrics["token_kl"] = float(transfer.detach())
            base = base + .1 * transfer
        return base + word_risk * risk if word_risk else base


def main():
    args = arguments()
    os.umask(0o077)
    start = time.monotonic()
    def expired():
        return args.max_seconds > 0 and time.monotonic() - start >= args.max_seconds

    def log(event, **fields):
        print(json.dumps(dict(event=event, seconds=round(time.monotonic()-start, 2), **fields)), flush=True)

    args.output = public_path(args.output)
    args.base = public_path(args.base)
    args.data = public_path(args.data)
    if args.output.exists() and any(args.output.iterdir()):
        raise ValueError("Choose a new or empty output folder.")
    if args.device == "cuda" and not torch.cuda.is_available():
        raise RuntimeError("CUDA unavailable. Pass --device cpu for a local smoke test.")
    torch.set_num_threads(args.threads)
    torch.set_num_interop_threads(1)
    torch.manual_seed(args.seed)
    rng = random.Random(args.seed)
    augmentation_rng = random.Random(args.seed + 1)
    transfer_rng = random.Random(args.seed + 2)
    cuda = args.device == "cuda"
    bf16 = cuda and not args.fp32 and torch.cuda.is_bf16_supported()
    if cuda:
        torch.backends.cuda.matmul.allow_tf32 = not args.fp32
        torch.backends.cudnn.allow_tf32 = not args.fp32
    with args.base.open("rb") as f:
        base_sha = hashlib.file_digest(f, "sha256").hexdigest()
    os.environ["LIPSYNC_MODEL"] = str(args.base)
    from avsr import Recognizer
    model = Recognizer(training=True)
    rows, corpus_sha = dataset(args, model)
    extra_paths = set()
    if args.auxiliary:
        from types import SimpleNamespace
        from pool_schedule import validate_sources, epoch_rows
        aux = public_path(args.auxiliary)
        validate_sources(args.data, aux)
        extra, extra_sha = dataset(SimpleNamespace(data=aux, limit=None), model)
        if args.aux_per_epoch > len(extra):
            raise ValueError("Not enough auxiliary examples")
        extra_paths = {r[1] for r in extra}
        rows.extend(extra)
        corpus_sha = hashlib.sha256((corpus_sha + extra_sha).encode()).hexdigest()
    args.output.mkdir(mode=0o700, parents=True, exist_ok=True)
    video = model.video.to(args.device)
    params = configure(video, args)
    origin = None
    if args.init_public:
        origin = initialize_public(params,args.init_public,args.init_sha256,base_sha)
    optimizer = torch.optim.AdamW(params.values(), lr=args.lr, fused=cuda)
    meta = dict(version=1, base_sha256=base_sha, dataset_sha256=corpus_sha, layers=args.layers,
                train_projection=args.train_projection, seed=args.seed, lr=args.lr,
                batch_size=args.batch_size, clips=len(rows), bf16=bf16, augment=args.augment,
                word_risk=args.word_risk,initial_sha256=args.init_sha256,
                initial_dataset_sha256=origin)
    if args.shift or extra_paths:
        meta.update(shift=args.shift, auxiliary_clips=len(extra_paths), aux_per_epoch=args.aux_per_epoch)
    if args.balance_sources:
        meta.update(balance_sources=True)
    if args.tempo or args.mix_style:
        meta.update(tempo=args.tempo, mix_style=args.mix_style)
    if args.teacher:
        import paired_teacher
        teacher_cache, coverage = paired_teacher.build(args, model, rows, corpus_sha, sys.modules[__name__])
        meta.update(coverage)
    log("ready", **meta, device=args.device, parameters=sum(p.numel() for p in params.values()))
    records = []
    guidance = {}
    rows.sort(key=lambda r: r[0])
    for offset in range(0, len(rows), args.batch_size):
        if expired():
            log("time_limit", stage="frontend")
            return
        chunk = rows[offset:offset+args.batch_size]
        with torch.autocast(args.device, dtype=torch.bfloat16, enabled=bf16):
            features = frontend(video, chunk, args.device)
            if args.augment:
                mirrors = frontend(video, chunk, args.device, mirror=True, shift=args.shift)
        for i, (n, _, _, y) in enumerate(chunk):
            row = (features[i, :n].clone(), y.to(args.device))
            if args.teacher:
                # Keep the association through shuffling, mirrors and temporal masks.
                # Every label tensor stays alive in records for the entire fit.
                guidance[id(row[1])] = teacher_cache.get(chunk[i][1].stem)
            records.append((*row, mirrors[i, :n].clone()) if args.augment else row)
        if len(records) == len(rows) or offset % (args.batch_size * args.log_every) == 0:
            log("frontend", processed=len(records), clips=len(rows))

    if extra_paths:
        primary, auxiliary = [], []
        for r, data in zip(rows, records, strict=True):
            (auxiliary if r[1] in extra_paths else primary).append(data)
        if args.balance_sources:
            main_weight, aux_weight = source_weights(len(primary), args.aux_per_epoch)
            primary_ids = {id(item) for item in primary}
    for epoch in range(1, args.epochs + 1):
        if extra_paths:
            records = epoch_rows(primary, auxiliary, epoch, args.seed, args.aux_per_epoch)
        rng.shuffle(records)
        progress, loss_sum = 0, 0.
        for step, offset in enumerate(range(0, len(records), args.batch_size), 1):
            if expired():
                break
            batch = records[offset:offset+args.batch_size]
            weights = ([main_weight if id(item) in primary_ids else aux_weight for item in batch]
                       if args.balance_sources else None)
            if args.augment:
                batch = [augmented_record(row, augmentation_rng) for row in batch]
            if args.tempo or args.mix_style:
                batch = transfer_views(batch, transfer_rng, tempo=args.tempo, mix_style=args.mix_style)
            optimizer.zero_grad(set_to_none=True)
            with torch.autocast(args.device, dtype=torch.bfloat16, enabled=bf16):
                metrics = {}
                loss = joint_loss(video, batch, word_risk=args.word_risk if epoch > 1 else 0.,
                                  tokens=model.tokens, metrics=metrics, weights=weights,
                                  teacher=[guidance[id(y)] for _, y in batch] if args.teacher else None)
            loss.backward()
            norm = torch.nn.utils.clip_grad_norm_(params.values(), 1., error_if_nonfinite=True)
            optimizer.step()
            progress += len(batch)
            loss_sum += loss.item() * len(batch)
            if step == 1 or step % args.log_every == 0 or progress == len(records):
                log("train", epoch=epoch, step=step, processed=progress, clips=len(records),
                    mean_loss=loss_sum/progress, gradient_norm=float(norm), **metrics)
        if progress:
            complete = progress == len(records)
            tag = "epoch" if complete else "partial"
            path = args.output / f"{tag}-{epoch:03d}.pt"
            packet = dict(**meta, epoch=epoch, complete=complete, processed=progress,
                          loss=loss_sum/progress, weights={k: p.detach().cpu() for k, p in params.items()})
            with atomic_writer(path) as out:
                torch.save(packet, out)
            del packet
            log("checkpoint", file=path.name, bytes=path.stat().st_size, complete=complete)
        if expired():
            log("time_limit", stage="training", epoch=epoch)
            return
    log("done", epochs=args.epochs)


if __name__ == "__main__":
    main()
