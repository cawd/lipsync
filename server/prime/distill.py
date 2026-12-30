"""Offline Auto-AVSR visual distillation. See README.md for the dataset contract."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import re
import sys

import torch
from torch import nn
from torch.nn import functional as F

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER))
from samples import validate_frames


def reject_private(path):
    path = path.resolve()
    roots = [SERVER / "data"]
    if os.environ.get("LIPSYNC_DATA"):
        roots.append(Path(os.environ["LIPSYNC_DATA"]))
    if any(path.is_relative_to(root.resolve()) for root in roots):
        raise ValueError("LipSync recordings are excluded from this experiment")
    return path


def dataset(manifest):
    manifest = reject_private(manifest)
    groups = {"train": [], "heldout": []}
    speakers, seen = {}, set()
    digest = hashlib.sha256()
    for number, line in enumerate(manifest.read_bytes().splitlines(), 1):
        row = json.loads(line)
        fields = ("path", "split", "text", "speaker", "license")
        if not all(isinstance(row.get(k), str) and row[k].strip() for k in fields):
            raise ValueError(f"Missing manifest field on line {number}")
        split, speaker = row["split"], row["speaker"].strip().casefold()
        if split not in groups or speakers.setdefault(speaker, split) != split:
            raise ValueError(f"Invalid split or speaker leakage on line {number}")
        relative = Path(row["path"])
        path = reject_private(manifest.parent / relative)
        if relative.is_absolute() or not path.is_relative_to(manifest.parent) or path.suffix != ".gray":
            raise ValueError(f"Expected a local .gray file beneath the manifest on line {number}")
        frames = path.read_bytes()
        validate_frames(frames)
        fingerprint = hashlib.sha256(frames).digest()
        if fingerprint in seen:
            raise ValueError(f"Duplicate footage on line {number}")
        seen.add(fingerprint)
        digest.update(line + fingerprint)
        groups[split].append((path, row["text"], fingerprint))
    if not all(groups.values()):
        raise ValueError("Provide both train and heldout rows")
    return groups, digest.hexdigest()


def make_student(video, indices):
    # Keep the teacher's frozen frontend and projection. Copy only the chosen
    # encoder blocks. Eval mode keeps batch normalization fixed on single clips.
    encoder = type(video.encoder)(num_blocks=len(indices))
    for block, index in zip(encoder.encoders, indices):
        block.load_state_dict(video.encoder.encoders[index].state_dict())
    encoder.after_norm.load_state_dict(video.encoder.after_norm.state_dict())
    head = nn.Linear(768, video.odim)
    head.load_state_dict(video.ctc.ctc_lo.state_dict())
    return nn.ModuleDict(dict(frontend=video.frontend, projection=video.proj_encoder,
                              encoder=encoder, head=head)).eval()


def load_student(path, device="cpu"):
    """Load the standalone student without the teacher checkpoint or dataset."""
    import avsr  # Registers the local Auto-AVSR source tree on sys.path.
    from espnet.nets.pytorch_backend.frontend.resnet import video_resnet
    from espnet.nets.pytorch_backend.encoder.conformer_encoder import ConformerEncoder

    packet = torch.load(path, map_location="cpu", weights_only=True)
    tokens = packet["tokens"]
    student = nn.ModuleDict(dict(
        frontend=video_resnet(), projection=nn.Linear(512, 768),
        encoder=ConformerEncoder(num_blocks=len(packet["indices"])), head=nn.Linear(768, len(tokens)),
    ))
    student.load_state_dict(packet["weights"])
    return student.eval().to(device), tokens


@torch.no_grad()
def project(student, frames, device):
    pixels = torch.frombuffer(bytearray(frames), dtype=torch.uint8).to(device).float()
    video = (pixels.view(1, -1, 1, 88, 88) / 255 - 0.421) / 0.165
    return student.projection(student.frontend(video))


def outputs(student, features):
    hidden = student.encoder(features, None)[0]
    return hidden, student.head(hidden)


def greedy(logits, tokens):
    ids = torch.unique_consecutive(logits[0].argmax(-1)).tolist()
    return "".join(tokens[i] for i in ids if not tokens[i].startswith("<")).replace("▁", " ").strip()


def words(text):
    return re.findall(r"[A-Z0-9']+", text.upper())


def errors(label, prediction):
    target = words(prediction)
    previous = list(range(len(target) + 1))
    for i, expected in enumerate(words(label), 1):
        row = [i]
        for j, actual in enumerate(target, 1):
            row.append(min(row[-1] + 1, previous[j] + 1, previous[j-1] + (expected != actual)))
        previous = row
    return previous[-1]


@torch.no_grad()
def example(record, student, teacher, device):
    path, text, fingerprint = record
    frames = path.read_bytes()
    if hashlib.sha256(frames).digest() != fingerprint:
        raise ValueError("Dataset changed during training")
    features = project(student, frames, device)
    hidden = teacher.encoder(features, None)[0]
    return features, hidden, teacher.ctc.ctc_lo(hidden)


def fit(args, groups, recognizer, indices):
    teacher = recognizer.video
    student = make_student(teacher, indices).to(args.device)
    teacher.encoder.to(args.device)
    teacher.ctc.to(args.device)
    trainable = [p for p in student.parameters() if p.requires_grad]
    optimizer = torch.optim.AdamW(trainable, lr=args.lr)
    rng = random.Random(args.seed)
    losses = []
    for epoch in range(args.epochs):
        rng.shuffle(groups["train"])
        running = 0.0
        for record in groups["train"]:
            features, target_hidden, target_logits = example(record, student, teacher, args.device)
            labels = recognizer.labels(record[1])
            needed = len(labels) + int((labels[1:] == labels[:-1]).sum())
            if not len(labels) or needed > features.size(1) or recognizer.ids.get("<unk>") in labels.tolist():
                raise ValueError("Empty, unknown or unalignable transcript. Check English labels and frame counts.")
            optimizer.zero_grad(set_to_none=True)
            hidden, logits = outputs(student, features)
            ctc = F.ctc_loss(logits.log_softmax(-1).transpose(0, 1), labels.to(args.device),
                             [features.size(1)], [len(labels)], blank=0)
            temperature = 2.0
            kl = F.kl_div((logits[0] / temperature).log_softmax(-1),
                          (target_logits[0] / temperature).softmax(-1), reduction="batchmean")
            loss = 0.5 * ctc + 0.4 * temperature**2 * kl + 0.1 * F.mse_loss(hidden, target_hidden)
            loss.backward()
            nn.utils.clip_grad_norm_(trainable, 1.0, error_if_nonfinite=True)
            optimizer.step()
            running += loss.item()
        losses.append(running / len(groups["train"]))
        print(f"Epoch {epoch+1}/{args.epochs} mean loss {losses[-1]:.5f}", flush=True)
    return student, losses


@torch.no_grad()
def evaluate(heldout, student, recognizer, device):
    teacher_errors = student_errors = total = 0
    for record in heldout:
        features, _, teacher_logits = example(record, student, recognizer.video, device)
        _, logits = outputs(student, features)
        total += len(words(record[1]))
        teacher_errors += errors(record[1], greedy(teacher_logits, recognizer.tokens))
        student_errors += errors(record[1], greedy(logits, recognizer.tokens))
    if not total:
        raise ValueError("No English words in held-out transcripts")
    return dict(words=total, teacher_errors=teacher_errors, student_errors=student_errors,
                teacher_wer=teacher_errors/total, student_wer=student_errors/total)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True, type=Path)
    parser.add_argument("--manifest", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--confirm-licensed-nonpersonal", action="store_true")
    parser.add_argument("--device", choices=("cpu", "cuda"), default="cpu")
    parser.add_argument("--layers", type=int, choices=range(2, 12), default=6)
    parser.add_argument("--lr", type=float, default=1e-5)
    parser.add_argument("--epochs", type=int, default=1)
    parser.add_argument("--seed", type=int, default=42)
    args = parser.parse_args()
    if not args.confirm_licensed_nonpersonal:
        parser.error("Requires --confirm-licensed-nonpersonal for a separate, authorized English corpus")
    if not (0 < args.lr < 1) or args.epochs < 1:
        parser.error("Use positive epochs and a learning rate between zero and one")
    if args.device == "cuda" and not torch.cuda.is_available():
        parser.error("CUDA requested but unavailable")
    base = reject_private(args.base)
    out = reject_private(args.out)
    if out.exists():
        parser.error("Choose a new output directory")
    groups, fingerprint = dataset(args.manifest)
    from avsr import Recognizer
    os.environ["LIPSYNC_MODEL"] = str(base)
    torch.manual_seed(args.seed)
    torch.set_num_threads(4)
    recognizer = Recognizer(training=True)
    indices = torch.linspace(0, 11, args.layers).round().int().tolist()
    student, losses = fit(args, groups, recognizer, indices)
    metrics = evaluate(groups["heldout"], student, recognizer, args.device)
    out.mkdir(parents=True)
    path = out / "student.pt"
    torch.save(dict(weights=student.cpu().state_dict(), tokens=recognizer.tokens, indices=indices), path)
    with base.open("rb") as f:
        base_hash = hashlib.file_digest(f, "sha256").hexdigest()
    metrics.update(indices=indices, seed=args.seed, lr=args.lr, train_loss=losses,
                   clips={k: len(v) for k, v in groups.items()}, base_sha256=base_hash,
                   dataset_sha256=fingerprint, device=args.device, torch_version=str(torch.__version__),
                   parameters=sum(p.numel() for p in student.parameters()), bytes=path.stat().st_size)
    (out / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    print(json.dumps(metrics))


if __name__ == "__main__":
    main()
