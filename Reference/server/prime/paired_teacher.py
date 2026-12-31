"""Public TaL transfer by matching token positions, without aligning video frames."""
import json
from types import SimpleNamespace

import torch
from torch.nn import functional as F
from torch.nn.utils.rnn import pad_sequence

SILENT_TRAIN = "56477326ab3d7ebcc8f02e52d70b6cd1ff51d8b652b988b5b8804ebbf83304a3"


def validate(primary, counterpart, silent_rows, voice_rows, *, same_view):
    """Require matching speaker, session, prompt, and tokenizer output."""
    def labels(folder):
        entries = json.loads((folder / "manifest.json").read_text())
        return {r["id"]: r["reference"] for r in entries}
    expected, actual = labels(primary), labels(counterpart)
    targets = {row[1].stem: row[3] for row in silent_rows}
    fingerprints = {row[2] for row in silent_rows}
    if (len(actual) != len(voice_rows) or len(expected) != len(silent_rows)
            or not actual or set(actual) != {row[1].stem for row in voice_rows}):
        raise ValueError("Invalid paired cohort")
    for _, path, digest, target in voice_rows:
        name = path.stem
        if (name not in targets or expected.get(name) != actual[name]
                or not torch.equal(targets[name], target)):
            raise ValueError("Pair did not match the training row")
        if not same_view and digest in fingerprints:
            raise ValueError("Silent copy in voiced population")


def eligible(logits, targets):
    """Omit end/padding and charge loss only where the teacher agrees with ground truth."""
    steps = logits[:len(targets)].float()
    return steps.softmax(-1) * (steps.argmax(-1) == targets).unsqueeze(-1)


def regularizer(logits, teacher):
    """Mean over eligible positions per clip. Unmatched examples contribute zero."""
    losses = []
    for row, probabilities in zip(logits, teacher, strict=True):
        if probabilities is None:
            losses.append(row.new_zeros((), dtype=torch.float))
            continue
        if probabilities.size(0) >= row.size(0) or probabilities.size(1) != row.size(1):
            raise ValueError("Invalid prefix dimensions")
        log_q = row[:len(probabilities)].float().log_softmax(-1)
        count = probabilities.sum().clamp_min(1)
        losses.append(F.kl_div(log_q, probabilities.detach(), reduction="sum") / count)
    return torch.stack(losses).mean()


@torch.no_grad()
def build(args, model, primary_rows, digest, ft):
    if digest != SILENT_TRAIN or args.auxiliary or args.limit:
        raise ValueError("Only the pinned silent training population is eligible")
    same_view = args.teacher == "selfview"
    folder = args.data if same_view else args.data.parent / "pairs"
    rows, identity = ft.dataset(SimpleNamespace(data=folder, limit=None), model)
    validate(args.data, folder, primary_rows, rows, same_view=same_view)
    video = model.video
    device = args.device
    rows.sort(key=lambda row: row[0])
    cache = {}
    for start in range(0, len(rows), args.batch_size):
        group = rows[start:start+args.batch_size]
        features = ft.frontend(video, group, device)
        lengths = torch.tensor([r[0] for r in group], device=device)
        valid = torch.arange(features.size(1), device=device)[None, :] < lengths[:, None]
        encoded = ft.encode(video, features, valid[:, None, :])
        labels = [r[3].to(device) for r in group]
        inputs = pad_sequence([torch.cat([y.new_tensor([video.sos]), y]) for y in labels],
                              batch_first=True, padding_value=video.eos)
        causal = torch.ones((inputs.size(1), inputs.size(1)), dtype=torch.bool, device=device).tril()[None]
        logits, _ = video.decoder(inputs, causal, encoded, valid[:, None, :])
        for sample, row, y in zip(group, logits, labels, strict=True):
            cache[sample[1].stem] = eligible(row, y)
    tokens = sum(len(r[3]) for r in primary_rows)
    kept = round(float(torch.stack([v.sum() for v in cache.values()]).sum()))
    if kept == 0:
        raise ValueError("No teacher coverage")
    return cache, dict(teacher=args.teacher, teacher_sha256=identity,
                       pairs=len(cache), kept_tokens=kept, train_tokens=tokens, kl_weight=.1)
