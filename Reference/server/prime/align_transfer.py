"""Distill matched TaL articulation at visual Conformer block six. Research only.

In a fresh public /work with the Prime scripts, vendor/auto_avsr, base.pth,
prior.pt and extracted study.tar, keep the TaL CC BY-NC 4.0 SOURCE notices.

    sha256sum -c pairs-public.sha256 && tar xf pairs-public.tar
    python -Bu prime/align_transfer.py --public-data-only pilot

Or run fit then dev separately. Fit opens only train/ and pairs/. Both arms
learn a zero-initialized rank-32 correction to the frozen visual projection.
Only the challenger matches the time-varying part of the frozen voiced states.
The single unmatched clip and worst quartile still get normal supervision.

align/{control,aligned}.pt contain folded projection replacements relative to
prior.pt. dev writes aggregate decision.json, three public .pred files and, on
a win only, align/selected.pt with ALL mixed encoder replacements for base.pth.
Only after selection, on the previously used regression cohorts, run

    python -Bu prime/align_transfer.py --public-data-only test
    sha256sum -c liptype-public.sha256 && tar xf liptype-public.tar
    python -Bu prime/align_transfer.py --public-data-only phone > align/phone.jsonl

No paired examples, alignment, adapters or auxiliary inputs at inference.
"""
import argparse
from contextlib import contextmanager
import json
import math
import os
from pathlib import Path
import random
from statistics import median
import time
from types import SimpleNamespace

import torch
from torch.nn import functional as F

if __package__:
    from . import paired_report as paired
    from .export_tuned import TRAINABLE, apply_updates
    from .view_study import TEST
else:
    import paired_report as paired
    from export_tuned import TRAINABLE, apply_updates
    from view_study import TEST

beam, ft = paired.beam, paired.beam.ev.ft
OUT = Path("align")
ARMS = ("control", "aligned")
BLOCK, RANK, LR, EPOCHS = 5, 32, 2e-4, 3
BATCH = paired.BATCH
BAND, GAP = .2, .05
PROJECTION = "proj_encoder.weight"
PAIRS = "e95879e06b41363ea5d2e5a8646cffd25f72479ca6e3126c2d45ad58a0ac18f2"
# ft.dataset hashes ordered frames and transcripts, but not the join IDs.
MANIFESTS = {
    "train": "3299f5d66c104ef06a431128fd2b2ef1cefee75e30278139024b1c89c63f024c",
    "pairs": "4bf0cedfafddcf8d50f306c06ce90949ae409cc3c8b163f4d8dee9f07ff89093",
    "dev": "a29cb8020fcf6a684613a9640eba57a228c4a23f6ba745ab4ddf339952dd11c1",
    "test": "cf26ae3d0904748f360b3c8c09ff5379b98f96f0404d437102b96d81e76bcf39",
    "liptype": "ed8582e5909f5654009d319e3be47723353cb42315da08bb566e6a58ac0d2744",
}
TOKENIZER = "2c1d648ccf5fdce6612ecbea2ffbd1cab5aabc90458781186175c3911c4bdb1e"
UNITS = "29001d967ad290e28f6f1d7d47e07e314354bf67d3b1f494e936fa2fed9a9122"
PHONE_INVENTORY = "5989ad62a6504470b647809efa49fcaa325c09ee457649db61b6081dd65d7158"
PHONE_VALID = "5b51d5cdbe421b0eaf96ebf969e568032e6ca036da1436e7ecab4625bb8dbb13"
RECIPE = dict(base=paired.BASE, prior=paired.PUBLIC_PRIOR, train=paired.TRAIN, pairs=PAIRS,
              tokenizer=TOKENIZER, units=UNITS, block=BLOCK, rank=RANK, lr=LR, epochs=EPOCHS,
              batch_size=BATCH, seed=paired.SEED, band=BAND, gap=GAP, bf16=True,
              augment=True, shift=True, clips=555, updates=EPOCHS*math.ceil(555/BATCH))


def log(event, **fields):
    print(json.dumps(dict(event=event, **fields), allow_nan=False), flush=True)


def write(name, value):
    path = OUT / name
    if path.exists() or path.is_symlink():
        raise FileExistsError(path)
    with ft.atomic_writer(path) as stream:
        if path.suffix == ".pt":
            torch.save(value, stream)
        else:
            stream.write(json.dumps(value, allow_nan=False).encode())


def read_report(name):
    path = OUT / name
    if path.is_symlink() or not path.is_file():
        raise ValueError("Expected a local trial report")
    return json.loads(path.read_bytes())


def dtw(cost):
    """Minimum-cost end-to-end path. Time band is relative to each duration.

    Moves advance either clock or both. Prefer diagonals on ties. A small
    charge for one-sided steps discourages long spurious runs on static lips.
    Do the short, irregular recurrence on CPU with one transfer per pair.
    """
    if cost.ndim != 2 or min(cost.shape) < 1 or max(cost.shape) > 375:
        raise ValueError("Invalid alignment dimensions")
    cost = cost.detach().float().cpu()
    if not torch.isfinite(cost).all() or cost.min() < 0 or cost.max() > 2:
        raise ValueError("Invalid cosine distance")
    n, m = cost.shape
    cells = cost.tolist()
    # Widen for coarse clocks to guarantee a connected path, even at 1:N.
    band = max(BAND, 1 / max(1, min(n, m) - 1))
    acc = [[math.inf] * (m + 1) for _ in range(n + 1)]
    acc[0][0] = 0.
    for i in range(1, n + 1):
        t = (i - 1) / max(1, n - 1)
        lo = max(0, math.floor((t - band) * (m - 1)))
        hi = min(m - 1, math.ceil((t + band) * (m - 1)))
        prev, row = acc[i - 1], acc[i]
        for j in range(lo + 1, hi + 2):
            row[j] = cells[i-1][j-1] + min(prev[j-1], prev[j] + GAP, row[j-1] + GAP)
    path = []
    i, j = n, m
    while i and j:
        path.append((i-1, j-1))
        diagonal, up, left = acc[i-1][j-1], acc[i-1][j] + GAP, acc[i][j-1] + GAP
        if diagonal <= min(up, left):
            i, j = i-1, j-1
        elif up <= left:
            i -= 1
        else:
            j -= 1
    if i or j or not math.isfinite(acc[n][m]):
        raise ValueError("No complete alignment")
    return path[::-1], acc[n][m] / len(path)


def articulation(x):
    """Remove the clip's static component before comparing frame directions."""
    x = x.float()
    return F.normalize(x - x.mean(0), dim=-1, eps=1e-4)


@torch.no_grad()
def align(silent, voiced):
    if (silent.ndim != 2 or voiced.ndim != 2 or silent.shape[1] != voiced.shape[1]
            or not silent.shape[1] or silent.device != voiced.device):
        raise ValueError("Invalid paired states")
    with torch.autocast(silent.device.type, enabled=False):
        x, y = articulation(silent), articulation(voiced)
        path, score = dtw((1 - x @ y.T).clamp(0, 2))
        # Average unit vectors without renormalizing. The resulting dot product
        # equals mean similarity over all matches for ONE silent frame.
        weights = torch.zeros(len(x), len(y))
        rows, columns = zip(*path)
        weights[list(rows), list(columns)] = 1
        target = (weights / weights.sum(1, keepdim=True)).to(y.device) @ y
    return target, score


def state_loss(states, lengths, targets):
    """Equal weight per utterance, including a zero for absent/rejected pairs."""
    if states.ndim != 3 or not len(states):
        raise ValueError("Invalid batch of hidden states")
    with torch.autocast(states.device.type, enabled=False):
        total = states[:, :0].float().sum()
        for x, n, target in zip(states, lengths, targets, strict=True):
            if not 0 < n <= len(x):
                raise ValueError("Invalid unpadded length")
            if target is None:
                continue
            if x[:n].shape != target.shape:
                raise ValueError("Misaligned frame targets")
            similarity = (articulation(x[:n]) * target.detach().float()).sum(-1)
            total = total + (1 - similarity.clamp(-1, 1)).mean()
        return total / len(states)


@contextmanager
def capture(video):
    # This is the block output before the relative-position tuple is rewrapped.
    outputs = []
    layer = video.encoder.encoders[BLOCK].norm_final
    hook = layer.register_forward_hook(lambda _, args, value: outputs.append(value))
    try:
        yield outputs
    finally:
        hook.remove()


def checked_folder(name):
    folder = Path(name)
    if folder.is_symlink() or paired.digest(ft.public_path(folder) / "manifest.json") != MANIFESTS[name]:
        raise ValueError("Expected the pinned public " + name + " manifest")
    return folder


def phone_folder():
    folder = checked_folder("liptype")
    inventory = folder / "inventory.json"
    if paired.digest(inventory) != PHONE_INVENTORY or paired.digest(folder / "valid.json") != PHONE_VALID:
        raise ValueError("Wrong LipType inventory or tracked cohort")
    for row in json.loads(inventory.read_bytes()):
        if "sha256" in row and paired.digest(folder / (row["id"] + ".gray")) != row["sha256"]:
            raise ValueError("LipType video changed")
    return folder


def training_rows(model):
    rows = []
    for name, expected, count in (("train", paired.TRAIN, 555), ("pairs", PAIRS, 554)):
        data, digest = ft.dataset(SimpleNamespace(data=checked_folder(name), limit=None), model)
        if digest != expected or len(data) != count:
            raise ValueError("Wrong public training population")
        rows.append(sorted(data, key=lambda r: r[0]))
    silent, voiced = rows
    labels = {r[1].stem: r[3] for r in silent}
    pixels = {r[2] for r in silent}
    for _, path, fingerprint, y in voiced:
        if path.stem not in labels or not torch.equal(labels[path.stem], y) or fingerprint in pixels:
            raise ValueError("Unmatched training label or repeated video")
    return silent, voiced


def retain(pairs):
    """Drop floor(N/4) highest training costs, with stable ID tie breaks."""
    if not pairs or any(not math.isfinite(score) for _, score in pairs.values()):
        raise ValueError("Missing or nonfinite training alignment")
    keys = sorted(pairs, key=lambda key: (pairs[key][1], key))
    return {key: pairs[key][0] for key in keys[:len(keys) - len(keys)//4]}


@torch.no_grad()
def cache(model):
    silent, voiced = training_rows(model)
    video = model.video
    device = video.proj_encoder.weight.device
    teachers, pairs, groups = {}, {}, []
    # Finish all clean teacher forwards before constructing either adapter.
    for source, rows in (("voiced", voiced), ("silent", silent)):
        for start in range(0, len(rows), BATCH):
            chunk = rows[start:start+BATCH]
            features = ft.frontend(video, chunk, device)
            sizes = torch.tensor([r[0] for r in chunk], device=features.device)
            mask = torch.arange(features.size(1), device=features.device)[None, :] < sizes[:, None]
            with capture(video) as outputs:
                ft.encode(video, features, mask[:, None, :])
            states, = outputs
            if source == "silent":
                mirror = ft.frontend(video, chunk, device, mirror=True, shift=True)
                groups.append([])
            for i, (n, path, _, label) in enumerate(chunk):
                key = path.stem
                if source == "voiced":
                    teachers[key] = states[i, :n].clone()
                else:
                    if key in teachers:
                        pairs[key] = align(states[i, :n], teachers.pop(key))
                    views = (features[i, :n].clone(), label.to(device), mirror[i, :n].clone())
                    groups[-1].append((key, views))
        log("cache", source=source, clips=len(rows))
    if teachers or len(pairs) != len(voiced):
        raise ValueError("Incomplete training pairing")
    targets = retain(pairs)
    stats = dict(matched=len(pairs), kept=len(targets), unmatched=len(silent)-len(pairs),
                 speakers=len({paired.speaker(k) for k in targets}),
                 frames=sum(map(len, targets.values())), max_kept_cost=max(pairs[k][1] for k in targets),
                 median_cost=median(cost for _, cost in pairs.values()))
    log("alignment", **stats)
    return groups, targets, stats


def objectives(video, batch, targets):
    with capture(video) as outputs:
        joint = ft.joint_loss(video, batch)
    hidden, = outputs
    return joint, state_loss(hidden, [len(x) for x, _ in batch], targets)


def calibrate(video, groups, targets, adapter):
    """Fix the scale once, using five training length strata before step one.

    Target half the supervised gradient norm on the initially zero up matrix.
    This avoids choosing a cosine weight using held-out error counts.
    """
    ratios = []
    for q in (1, 3, 5, 7, 9):
        group = groups[q * len(groups) // 10]
        labels = [targets.get(k) for k, _ in group]
        if all(t is None for t in labels):
            continue
        batch = [(x, y) for _, (x, y, _) in group]
        joint, state = objectives(video, batch, labels)
        g, = torch.autograd.grad(joint, adapter.up.weight, retain_graph=True)
        h, = torch.autograd.grad(state, adapter.up.weight)
        ratio = float(g.norm() / h.norm().clamp_min(1e-8))
        if not math.isfinite(ratio) or not h.any():
            raise ValueError("Invalid gradient calibration")
        ratios.append(ratio)
    if not ratios or min(ratios) <= 0:
        raise ValueError("No usable calibration batches")
    return min(100., .5 * median(ratios))


def fit_arm(video, groups, targets, arm):
    from avsr import ProjectionAdapter
    if arm not in ARMS or video.training or any(p.requires_grad for p in video.parameters()):
        raise ValueError("Expected a frozen public reader")
    torch.manual_seed(paired.SEED)
    order, views = random.Random(paired.SEED), random.Random(paired.SEED + 1)
    indices = list(range(len(groups)))
    layer = video.proj_encoder
    adapter = ProjectionAdapter(layer, rank=RANK).to(layer.weight.device)
    optimizer = torch.optim.AdamW(adapter.parameters(), lr=LR, fused=layer.weight.is_cuda)
    hook = layer.register_forward_hook(lambda _, args, out: out + adapter(args[0]))
    start = time.monotonic()
    try:
        weight = calibrate(video, groups, targets, adapter) if arm == "aligned" else 0.
        for epoch in range(1, EPOCHS + 1):
            order.shuffle(indices)
            joint_sum = state_sum = count = 0
            for i in indices:
                group = groups[i]
                batch = [ft.augmented_record(record, views) for _, record in group]
                optimizer.zero_grad(set_to_none=True)
                with torch.autocast("cuda", dtype=torch.bfloat16, enabled=layer.weight.is_cuda):
                    if weight:
                        joint, state = objectives(video, batch, [targets.get(k) for k, _ in group])
                    else:
                        joint = ft.joint_loss(video, batch)
                        state = joint.new_zeros(())
                    loss = joint + weight * state
                if not torch.isfinite(loss):
                    raise ValueError("Nonfinite visual objective")
                loss.backward()
                torch.nn.utils.clip_grad_norm_(adapter.parameters(), 1., error_if_nonfinite=True)
                optimizer.step()
                count += len(group)
                joint_sum += float(joint.detach()) * len(group)
                state_sum += float(state.detach()) * len(group)
            log("epoch", arm=arm, epoch=epoch, clips=count, updates=len(indices)*epoch,
                joint=joint_sum/count, cosine=state_sum/count, weight=weight,
                seconds=round(time.monotonic()-start, 2))
        with torch.no_grad():
            matrix = layer.weight + adapter.up.weight @ adapter.down.weight
            if not torch.isfinite(matrix.half()).all():
                raise ValueError("Invalid folded projection")
            return matrix.cpu(), weight
    finally:
        hook.remove()


def fit(model):
    OUT.mkdir(mode=0o700)
    groups, targets, coverage = cache(model)
    packets, weights = {}, {}
    for arm in ARMS:
        projection, weight = fit_arm(model.video, groups, targets, arm)
        name = arm + ".pt"
        write(name, dict(recipe=RECIPE, arm=arm, coverage=coverage, state_weight=weight,
                         weights={PROJECTION: projection}))
        packets[arm] = paired.digest(OUT / name)
        weights[arm] = weight
    write("fit.json", dict(recipe=RECIPE, packets=packets, coverage=coverage, state_weight=weights["aligned"]))


def restore(video, arm, report):
    if arm not in ARMS or report["recipe"] != RECIPE:
        raise ValueError("Unexpected visual trial")
    path = OUT / (arm + ".pt")
    if paired.digest(path) != report["packets"][arm]:
        raise ValueError("Changed trial packet")
    packet = torch.load(path, map_location="cpu", weights_only=True)
    weight = packet["state_weight"]
    matrix = packet["weights"].get(PROJECTION)
    if (packet["recipe"] != RECIPE or packet["arm"] != arm or packet["coverage"] != report["coverage"]
            or set(packet["weights"]) != {PROJECTION} or not isinstance(matrix, torch.Tensor)
            or matrix.dtype != torch.float32 or not 0 < report["state_weight"] <= 100
            or weight != (0 if arm == "control" else report["state_weight"])):
        raise ValueError("Incompatible projection packet")
    apply_updates(video, packet["weights"])
    return packet


def select(scores):
    if set(scores) != {"prior", *ARMS} or any(
            (s["clips"], s["words"]) != (97, 761) or type(s["errors"]) is not int
            or type(s["exact"]) is not int or not 0 <= s["exact"] <= 97 or s["errors"] < 0
            for s in scores.values()):
        raise ValueError("Incomplete development comparison")
    if (scores["prior"]["errors"], scores["prior"]["exact"]) != (435, 5):
        raise ValueError("Baseline not reproduced")
    result = scores["aligned"]
    if result["exact"] >= 5 and result["errors"] < min(435, scores["control"]["errors"]):
        return "aligned"
    return None


def selected_metadata(report):
    return dict(base_sha256=paired.BASE, initial_sha256=paired.PUBLIC_PRIOR, dataset_sha256=paired.TRAIN,
                layers=list(range(12)), train_projection=True, epoch=EPOCHS, clips=555, processed=555,
                complete=True, recipe=RECIPE, arm="aligned", state_weight=report["state_weight"],
                coverage=report["coverage"], projection_packet_sha256=report["packets"]["aligned"])


def check_winner():
    decision = read_report("decision.json")
    path = OUT / "selected.pt"
    if (decision["recipe"] != RECIPE or decision["dev"] != paired.SPLIT or decision["beam"] != paired.WIDTH
            or select(decision["scores"]) != "aligned" or decision["winner"] != "aligned"
            or paired.digest(path) != decision["sha256"]):
        raise ValueError("Only the frozen development winner can run regression checks")
    # Compare metadata and the complete parameter list without materializing
    # another copy of either large encoder in RAM.
    packet = torch.load(path, map_location="cpu", weights_only=True, mmap=True)
    prior = torch.load("prior.pt", map_location="cpu", weights_only=True, mmap=True)
    if (any(packet.get(k) != v for k, v in selected_metadata(decision).items())
            or set(packet["weights"]) != set(prior["weights"])):
        raise ValueError("Incomplete or unrelated encoder packet")
    return path


def freeze(video, report):
    # A projection by itself would silently score against stock in the phone
    # tool. Include all mixed replacements, excluding buffers and frozen heads.
    restore(video, "aligned", report)
    weights = {k: p.detach().cpu() for k, p in video.named_parameters() if k.startswith(TRAINABLE)}
    write("selected.pt", dict(selected_metadata(report), weights=weights))
    return paired.digest(OUT / "selected.pt")


@torch.inference_mode()
def evaluate(model, split):
    if split not in ("dev", "test"):
        raise ValueError("Expected a public evaluation split")
    dev = split == "dev"
    if dev:
        report = read_report("fit.json")
        names = ("prior", *ARMS)
    else:
        selected = check_winner()
        names = ("prior", "aligned")
    folder = checked_folder(split)
    args = SimpleNamespace(data=folder, limit=None, batch_size=BATCH, device="cuda")
    batches, digest = beam.ev.cache_data(args, model)
    if digest != (paired.SPLIT if dev else TEST):
        raise ValueError("Unexpected evaluation data")
    rows = json.loads((folder / "manifest.json").read_bytes())
    rows.sort(key=lambda r: (folder / (r["id"] + ".gray")).stat().st_size)
    groups = [paired.speaker(r["id"]) for r in rows]
    refs = [ref for _, labels in batches for ref in labels]
    counts = [len(beam.ev.words(r)) for r in refs]
    if (refs != [r["reference"] for r in rows] or len(set(groups)) != 12
            or (len(rows), sum(counts)) != ((97, 761) if dev else (101, 812))):
        raise ValueError("Misaligned evaluation cohort")
    inputs = [([(x, None) for x, _ in batch], []) for batch, _ in batches]
    scores, errors, predictions = {}, {}, {}
    for name in names:
        if name != "prior":
            if dev:
                restore(model.video, name, report)
            else:
                packet = torch.load(selected, map_location="cpu", weights_only=True)
                apply_updates(model.video, packet["weights"])
        answers = beam.predict(model, inputs, paired.WIDTH)
        scores[name], errors[name] = paired.metrics(refs, answers)
        log("score", split=split, arm=name, **scores[name])
        if dev:
            predictions[name] = [dict(id=r["id"], text=h[0]) for r, h in zip(rows, answers, strict=True)]
    comparisons = {a + "_vs_" + b: paired.compare(groups, counts, errors[b], errors[a])
                   for i, a in enumerate(names) for b in names[:i]}
    results = dict(scores=scores, comparisons=comparisons, beam=paired.WIDTH, recipe=RECIPE)
    if not dev:
        if (scores["prior"]["errors"], scores["prior"]["exact"]) != (560, 0):
            raise ValueError("Test baseline not reproduced")
        write("regression.json", dict(results, test=TEST, sha256=paired.digest(selected)))
        return
    winner = select(scores)
    sha = freeze(model.video, report) if winner else None
    for name, rows in predictions.items():
        write(name + ".pred", rows)
    write("decision.json", dict(results, dev=digest, winner=winner, sha256=sha, state_weight=report["state_weight"],
                                packets=report["packets"], coverage=report["coverage"]))
    log("decision", winner=winner, sha256=sha, **comparisons)


def main(job):
    from avsr import ROOT, Recognizer
    torch.set_num_threads(1)
    base, source = Path("base.pth"), Path("prior.pt")
    spm = ROOT / "spm/unigram"
    for path, digest in ((base, paired.BASE), (source, paired.PUBLIC_PRIOR),
                         (spm / "unigram5000.model", TOKENIZER), (spm / "unigram5000_units.txt", UNITS)):
        if path.is_symlink() or paired.digest(ft.public_path(path)) != digest:
            raise ValueError("Wrong public model or vocabulary")
    ft.public_path(OUT)
    if OUT.is_symlink():
        raise ValueError("Linked output directory")
    if job == "phone":
        from liptype_score import main as score_phone
        selected = check_winner()
        score_phone(phone_folder(), selected)
        return
    os.environ["LIPSYNC_MODEL"] = str(base.resolve())
    model = Recognizer(training=True)
    prior = torch.load(source, map_location="cpu", weights_only=True)
    paired.verify_packet(prior, "prior")
    apply_updates(model.video, prior["weights"])
    del prior
    model.video.eval().requires_grad_(False).cuda()
    if job in ("pilot", "fit"):
        if not torch.cuda.is_bf16_supported():
            raise RuntimeError("Training requires a BF16-capable CUDA worker")
        fit(model)
    if job != "fit":
        evaluate(model, "test" if job == "test" else "dev")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("job", choices=["pilot", "fit", "dev", "test", "phone"], nargs="?", default="pilot")
    os.umask(0o077)
    main(cli.parse_args().job)
