"""Paired public TaL continuation with a training-only block-six CTC loss.

In an isolated /work with base.pth, prior.pt, extracted study.tar (including
SOURCE notices), the Prime scripts, avsr.py, samples.py and vendor/auto_avsr:

    python -Bu prime/intermediate_ctc.py --public-data-only

Python 3.11+, CUDA PyTorch 2.6+ with BF16, NumPy and SentencePiece. Budget a
few minutes on an H100 for 930 updates plus three development decodes. Only
a passing pair triggers a second 930 updates and two more decodes. The first
pair always supplies the candidate. The repeat can veto it, never replace it.

Read intermediate/decision.json. Only a confirmed win writes midpoint.pt,
a complete set of replacement parameters for base.pth. Add --regression
to the first command for an automatic gated TaL check, or later run:

    python -Bu prime/intermediate_ctc.py --public-data-only test
    # Optional, after verifying and extracting liptype-public.tar:
    python -Bu prime/intermediate_ctc.py --public-data-only phone > intermediate/phone.jsonl

No regression scores select a checkpoint. All model use is research only.
"""
import argparse
from contextlib import contextmanager
from copy import deepcopy
import json
import os
from pathlib import Path
import random
import time
from types import SimpleNamespace

import torch
import torch.nn.functional as F
from torch.nn.utils.rnn import pad_sequence

if __package__:
    from . import align_transfer as public
else:
    import align_transfer as public

paired, beam, ft = public.paired, public.beam, public.ft
OUT = Path("intermediate")
BATCH, EPOCHS, LR = 6, 5, 4e-6
BLOCK, SHARE = 6, .3
SEEDS = (42, 43)
RECIPE = dict(base_sha256=paired.BASE, initial_sha256=paired.PUBLIC_PRIOR,
              dataset_sha256=paired.TRAIN, layers=list(range(12)), train_projection=True,
              augment=True, shift=True, bf16=True, word_risk=0., clips=555, batch_size=BATCH,
              epoch=EPOCHS, lr=LR, updates=465, ctc_weight=.1, intermediate_block=BLOCK,
              intermediate_fraction=SHARE)


def encode(video, features, valid):
    """One padded, masked forward. Keep the midpoint in the autograd graph."""
    captures = []

    def capture(_block, _args, result):
        states = result[0]
        captures.append(states[0] if isinstance(states, tuple) else states)

    handle = video.encoder.encoders[BLOCK - 1].register_forward_hook(capture)
    try:
        final = ft.encode(video, features, valid)
    finally:
        handle.remove()
    middle, = captures
    if video.encoder.normalize_before:
        middle = video.encoder.after_norm(middle)
    if middle.shape != final.shape:
        raise ValueError("Midpoint must preserve frame alignment")
    return final, middle


def ctc_cost(logits, labels, lengths, counts, blank):
    with torch.autocast(logits.device.type, enabled=False):
        return F.ctc_loss(logits.float().log_softmax(-1).transpose(0, 1).contiguous(),
                          labels, lengths, counts, blank=blank, reduction="none")


def objective(video, batch, share=SHARE):
    """Challenger only. Mirror ft.joint_loss, mixing CTC before length normalization."""
    if not 0 <= share <= 1:
        raise ValueError("Invalid intermediate CTC fraction")
    features, labels = zip(*batch)
    x = pad_sequence(features, batch_first=True)
    lengths = torch.tensor([len(f) for f in features], device="cpu", dtype=torch.long)
    counts = torch.tensor([len(y) for y in labels], device="cpu", dtype=torch.long)
    valid = (torch.arange(x.size(1), device=x.device)[None, :] < lengths.to(x.device)[:, None])[:, None, :]
    final, middle = encode(video, x, valid)
    sos = labels[0].new_tensor([video.sos])
    eos = labels[0].new_tensor([video.eos])
    inputs = pad_sequence([torch.cat([sos, y]) for y in labels], batch_first=True, padding_value=video.eos)
    expected = pad_sequence([torch.cat([y, eos]) for y in labels], batch_first=True, padding_value=video.ignore_id)
    causal = torch.ones((inputs.size(1), inputs.size(1)), dtype=torch.bool, device=x.device).tril()[None]
    predicted, _ = video.decoder(inputs, causal, final, valid)
    tokens = torch.cat(labels)
    last = ctc_cost(video.ctc.ctc_lo(final), tokens, lengths, counts, video.blank)
    mid = ctc_cost(video.ctc.ctc_lo(middle), tokens, lengths, counts, video.blank)
    with torch.autocast(x.device.type, enabled=False):
        ctc = (1 - share) * last + share * mid
        smoothing = video.criterion.smoothing
        targets = torch.full_like(predicted, smoothing / (video.odim - 1), dtype=torch.float32)
        targets.scatter_(2, expected.clamp_min(0).unsqueeze(-1), 1 - smoothing)
        att = F.kl_div(predicted.float().log_softmax(-1), targets, reduction="none").sum(-1)
        att = att.masked_fill(expected == video.ignore_id, 0.).sum(-1)
        return ((video.ctc_weight * ctc + (1 - video.ctc_weight) * att) / counts.to(x.device)).mean()


@contextmanager
def training_precision():
    # finetune.py enables TF32. Standalone attention_eval.py uses torch defaults.
    matmul, cudnn = torch.backends.cuda.matmul, torch.backends.cudnn
    previous = matmul.allow_tf32, cudnn.allow_tf32
    try:
        matmul.allow_tf32 = cudnn.allow_tf32 = True
        yield
    finally:
        matmul.allow_tf32, cudnn.allow_tf32 = previous


@torch.no_grad()
def cache_train(model):
    options = SimpleNamespace(data=public.checked_folder("train"), limit=None)
    rows, digest = ft.dataset(options, model)
    if digest != paired.TRAIN or len(rows) != 555:
        raise ValueError("Expected the pinned silent training set")
    rows.sort(key=lambda row: row[0])
    records = []
    with training_precision(), torch.autocast("cuda", dtype=torch.bfloat16):
        for start in range(0, len(rows), BATCH):
            chunk = rows[start:start+BATCH]
            clean = ft.frontend(model.video, chunk, "cuda")
            flip = ft.frontend(model.video, chunk, "cuda", mirror=True, shift=True)
            for i, (n, _, _, label) in enumerate(chunk):
                records.append((clean[i, :n].clone(), label.cuda(), flip[i, :n].clone()))
    return records


def batches(records, seed):
    # Match finetune.py's in-place shuffle of individual clips across epochs.
    order, augment = random.Random(seed), random.Random(seed + 1)
    items = list(records)
    for epoch in range(1, EPOCHS + 1):
        order.shuffle(items)
        for start in range(0, len(items), BATCH):
            yield epoch, [ft.augmented_record(row, augment) for row in items[start:start+BATCH]]


def fit(video, params, records, seed, arm):
    loss_fn = {"control": ft.joint_loss, "midpoint": objective}[arm]
    torch.manual_seed(seed)
    optimizer = torch.optim.AdamW(params.values(), lr=LR, fused=True)
    start = time.monotonic()
    count, total, updates = 0, 0., 0
    with training_precision():
        for epoch, batch in batches(records, seed):
            optimizer.zero_grad(set_to_none=True)
            with torch.autocast("cuda", dtype=torch.bfloat16):
                loss = loss_fn(video, batch)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(params.values(), 1., error_if_nonfinite=True)
            optimizer.step()
            count += len(batch)
            updates += 1
            total += loss.item() * len(batch)
            if count == len(records):
                public.log("epoch", arm=arm, seed=seed, epoch=epoch, updates=updates, clips=count,
                           loss=total/count, seconds=round(time.monotonic()-start, 2))
                count, total = 0, 0.
    if count or updates != RECIPE["updates"]:
        raise ValueError("Incomplete continuation")
    optimizer.zero_grad(set_to_none=True)


def write(name, value):
    path = OUT / name
    if path.exists() or path.is_symlink():
        raise FileExistsError(path)
    with ft.atomic_writer(path) as out:
        if path.suffix == ".pt":
            torch.save(value, out)
        else:
            out.write(json.dumps(value, allow_nan=False, indent=2).encode())


@torch.no_grad()
def evaluation_set(model, split):
    folder = public.checked_folder(split)
    options = SimpleNamespace(data=folder, limit=None, device="cuda", batch_size=BATCH)
    cached, digest = beam.ev.cache_data(options, model)
    if digest != {"dev": paired.SPLIT, "test": public.TEST}[split]:
        raise ValueError("Wrong evaluation split")
    rows = json.loads((folder / "manifest.json").read_bytes())
    rows.sort(key=lambda r: (folder / (r["id"] + ".gray")).stat().st_size)
    refs = [ref for _, labels in cached for ref in labels]
    ids = [r["id"] for r in rows]
    groups = [paired.speaker(key) for key in ids]
    counts = [len(beam.ev.words(ref)) for ref in refs]
    if (refs != [r["reference"] for r in rows] or len(set(groups)) != 12
            or (len(rows), sum(counts)) != {"dev": (97, 761), "test": (101, 812)}[split]):
        raise ValueError("Incomplete or misaligned evaluation data")
    # Strip even unused labels before calling the decoder.
    inputs = [([(x, None) for x, _ in batch], []) for batch, _ in cached]
    return SimpleNamespace(split=split, inputs=inputs, ids=ids, refs=refs, groups=groups, counts=counts)


@torch.inference_mode()
def score(model, data, name):
    predictions = beam.predict(model, data.inputs, paired.WIDTH)
    stats, errors = paired.metrics(data.refs, predictions)
    public.log("score", split=data.split, arm=name, **stats)
    if data.split == "dev":
        write(name + ".pred", [dict(id=k, text=p[0]) for k, p in zip(data.ids, predictions, strict=True)])
    return stats, errors


def compare(data, previous, candidate):
    result = paired.compare(data.groups, data.counts, previous, candidate)
    deltas = {}
    for person, before, after in zip(data.groups, previous, candidate, strict=True):
        deltas[person] = deltas.get(person, 0) + after - before
    # Include concentration without publishing any speaker identifiers.
    result["speaker_deltas_sorted"] = sorted(deltas.values())
    result["worst_delta_without_one_speaker"] = result["delta_errors"] - min(deltas.values())
    return result


def qualifies(scores):
    if set(scores) != {"prior", "control", "midpoint"} or any(
            (s["clips"], s["words"]) != (97, 761) or type(s["errors"]) is not int
            or s["errors"] < 0 or type(s["exact"]) is not int or not 0 <= s["exact"] <= 97
            for s in scores.values()):
        raise ValueError("Incomplete paired development comparison")
    if (scores["prior"]["errors"], scores["prior"]["exact"]) != (435, 5):
        raise ValueError("Development baseline did not reproduce")
    return scores["midpoint"]["errors"] < min(435, scores["control"]["errors"]) and scores["midpoint"]["exact"] >= 5


def confirmed(pairs):
    return (len(pairs) == len(SEEDS)
            and all(row["seed"] == seed and qualifies(row["scores"])
                    for seed, row in zip(SEEDS, pairs, strict=True)))


def pilot(model, params, origin):
    if model.video.ctc_weight != RECIPE["ctc_weight"]:
        raise ValueError("Expected the stock joint loss")
    OUT.mkdir(mode=0o700)
    # ESPnet casts cached positional encodings in place under BF16. Keep a
    # separate FP32 scoring model, as in a fresh attention_eval.py process.
    video = deepcopy(model.video)
    trainable = {k: p for k, p in video.named_parameters() if p.requires_grad}
    initial = {k: p.detach().clone() for k, p in params.items()}
    model.video.requires_grad_(False)
    data = evaluation_set(model, "dev")
    prior, baseline = score(model, data, "prior")
    if (prior["errors"], prior["exact"]) != (435, 5):
        raise ValueError("Development baseline did not reproduce")
    records = cache_train(model)
    pairs, frozen = [], None
    for seed in SEEDS:
        scores, costs = {"prior": prior}, {"prior": baseline}
        for arm in ("control", "midpoint"):
            video.load_state_dict(initial, strict=False)
            fit(video, trainable, records, seed, arm)
            model.video.load_state_dict(trainable, strict=False)
            name = arm if seed == SEEDS[0] else f"{arm}-{seed}"
            scores[arm], costs[arm] = score(model, data, name)
        comparisons = {a + "_vs_" + b: compare(data, costs[b], costs[a]) for a, b in
                       (("control", "prior"), ("midpoint", "prior"), ("midpoint", "control"))}
        passed = qualifies(scores)
        row = dict(seed=seed, scores=scores, comparisons=comparisons, passed=passed)
        pairs.append(row)
        public.log("pair", **row)
        if not passed:
            break
        if seed == SEEDS[0]:
            frozen = {k: p.detach().to("cpu", copy=True) for k, p in trainable.items()}
    winner, digest = None, None
    if confirmed(pairs):
        winner = "midpoint"
        packet = dict(RECIPE, version=1, seed=SEEDS[0], arm=winner, complete=True, processed=555,
                      initial_dataset_sha256=origin, weights=frozen)
        paired.verify_packet(packet, winner)
        write("midpoint.pt", packet)
        digest = paired.digest(OUT / "midpoint.pt")
    report = dict(recipe=RECIPE, dev=paired.SPLIT, beam=paired.WIDTH, decoder="attention_ctc",
                  speakers=12, bootstrap_draws=paired.DRAWS, pairs=pairs, winner=winner, sha256=digest,
                  reason="confirmed" if winner else f"failed_dev_seed_{pairs[-1]['seed']}")
    write("decision.json", report)
    public.log("decision", winner=winner, reason=report["reason"], sha256=digest)
    return winner


def selected():
    decision = OUT / "decision.json"
    if decision.is_symlink():
        raise ValueError("Linked decision")
    report = json.loads(decision.read_bytes())
    path = OUT / "midpoint.pt"
    if (report["recipe"] != RECIPE or report["dev"] != paired.SPLIT or report["speakers"] != 12
            or report["beam"] != paired.WIDTH or report["decoder"] != "attention_ctc"
            or report["winner"] != "midpoint" or not confirmed(report["pairs"])
            or paired.digest(path) != report["sha256"]):
        raise ValueError("Regression requires a frozen, confirmed development winner")
    packet = torch.load(path, map_location="cpu", weights_only=True, mmap=True)
    paired.verify_packet(packet, "midpoint")
    prior = torch.load("prior.pt", map_location="cpu", weights_only=True, mmap=True)
    if (any(packet.get(key) != value for key, value in RECIPE.items()) or packet["arm"] != "midpoint"
            or set(packet["weights"]) != set(prior["weights"])):
        raise ValueError("Incompatible selected parameters")
    return path, report["sha256"]


def regression(model, params):
    path, digest = selected()
    ft.initialize_public(params, Path("prior.pt"), paired.PUBLIC_PRIOR, paired.BASE)
    data = evaluation_set(model, "test")
    prior, before = score(model, data, "prior")
    if (prior["errors"], prior["exact"]) != (560, 0):
        raise ValueError("Test baseline did not reproduce")
    ft.initialize_public(params, path, digest, paired.BASE)
    trial, after = score(model, data, "midpoint")
    report = dict(test=public.TEST, sha256=digest, beam=paired.WIDTH, prior=prior, midpoint=trial,
                  paired=compare(data, before, after))
    write("regression.json", report)
    public.log("regression", **report)


def main(job, automatic):
    from avsr import ROOT, Recognizer
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    spm = ROOT / "spm/unigram"
    base, source = Path("base.pth"), Path("prior.pt")
    for path, expected in ((base, paired.BASE), (source, paired.PUBLIC_PRIOR),
                           (spm / "unigram5000.model", public.TOKENIZER),
                           (spm / "unigram5000_units.txt", public.UNITS)):
        if path.is_symlink() or paired.digest(ft.public_path(path)) != expected:
            raise ValueError("Wrong public model or vocabulary")
    ft.public_path(OUT)
    if OUT.is_symlink():
        raise ValueError("Linked output directory")
    if job == "phone":
        from liptype_score import main as score_phone
        path, _ = selected()
        score_phone(public.phone_folder(), path)
        return
    if job == "pilot" and not torch.cuda.is_bf16_supported():
        raise RuntimeError("Training requires BF16 CUDA")
    os.environ["LIPSYNC_MODEL"] = str(base.resolve())
    model = Recognizer(training=True)
    model.video.cuda()
    params = ft.configure(model.video, SimpleNamespace(layers=RECIPE["layers"], train_projection=True))
    origin = ft.initialize_public(params, source, paired.PUBLIC_PRIOR, paired.BASE)
    if job == "pilot":
        winner = pilot(model, params, origin)
        if not winner or not automatic:
            return
    regression(model, params)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--regression", action="store_true", help="Run TaL test only on a confirmed win")
    cli.add_argument("job", choices=("pilot", "test", "phone"), nargs="?", default="pilot")
    args = cli.parse_args()
    if args.job != "pilot" and args.regression:
        cli.error("Use --regression with pilot only")
    os.umask(0o077)
    main(args.job, args.regression)
