"""Isolated Mac LoRA study. No writes to the speaker or installed app.

Select rate and pass count on correction phrases disjoint from all calibration.
Then refit with feedback and run one stock/active/challenger promotion check.
"""
import argparse
import hashlib
import json
import os
import random
import tempfile
import time
from collections import defaultdict
from pathlib import Path

import torch

from cleanup import words
from corrections import training_samples
from samples import atomic_writer, load_samples
from train import _fits_ctc, _phrase_key, joint_loss, split, word_errors


def transfer_samples(model, calibration, corrections):
    """Keep every calibration video and phrase out of transfer scoring."""
    seen = {v for _, v in calibration}
    excluded = {_phrase_key(t) for t, _ in calibration}
    feedback = []
    for phrase, video in reversed(corrections):
        if video in seen or _phrase_key(phrase) in excluded:
            continue
        seen.add(video)
        f = model.features(video)
        if _fits_ctc(model.labels(phrase), f.size(1)):
            feedback.append((phrase, f))
    return feedback


def aggregate(model, rows, adapter):
    grouped = defaultdict(list)
    errors = exact = total = 0
    with torch.no_grad():
        for text, features in rows:
            beams = model.hypotheses(features, adapter)
            e = word_errors(text, beams[0] if beams else "")
            n = len(words(text))
            grouped[_phrase_key(text)].append(e / n)
            errors += e
            exact += int(e == 0)
            total += n
    return dict(errors=errors, words=total, exact=exact, clips=len(rows),
                phrase_wer=round(sum(sum(g)/len(g) for g in grouped.values()) / len(grouped), 5))


def fit(model, rows, rate, passes):
    from avsr import ProjectionAdapter
    torch.manual_seed(42)
    shuffle = random.Random(42)
    adapter = ProjectionAdapter(model.video.proj_encoder)
    optimizer = torch.optim.AdamW(adapter.parameters(), lr=rate)
    rows = rows.copy()
    for epoch in range(1, passes + 1):
        shuffle.shuffle(rows)
        for labels, features in rows:
            optimizer.zero_grad(set_to_none=True)
            encoded = model.encode(features, adapter)
            loss = joint_loss(model.video, encoded, labels)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(adapter.parameters(), 1, error_if_nonfinite=True)
            optimizer.step()
        yield epoch, adapter


def check_folds(model, base, rate, passes):
    """Repeat the chosen configuration on the training-only lighting folds."""
    from adapter_study import folds
    slots = dict(zip((i for i in range(24) if i % 4 != 3), base, strict=True))
    features = {k: (t, model.features(v)) for k, (t, v) in slots.items()}
    for index, (fit_ids, test_ids) in enumerate(folds()):
        rows = [(model.labels(features[k][0]), features[k][1]) for k in fit_ids]
        for _, adapter in fit(model, rows, rate, passes):
            pass
        test = [features[k] for k in test_ids]
        result = aggregate(model, test, adapter)
        print(json.dumps(dict(stage="fold", fold=index, rate=rate, epochs=passes,
                              **result)), flush=True)


def save_report(folder, results, rate, epochs):
    """Attach aggregate results to the exact private artifacts evaluated."""
    validation = {r["model"]: {k: r[k] for k in ("errors", "words", "exact", "clips", "phrase_wer")}
                  for r in results if r["stage"] == "validation"}
    if set(validation) != {"stock", "active", "candidate"}:
        raise ValueError("The validation comparison is incomplete.")
    files = ["projection.bin", "candidate/adapter.pt"]
    report = dict(version=1, seed=42, threads=3, selected_rate=rate, selected_epochs=epochs,
                  validation=validation, transfer=[r for r in results if r["stage"] == "transfer"],
                  sha256={f: hashlib.sha256((folder / f).read_bytes()).hexdigest() for f in files})
    with atomic_writer(folder / "report.json") as output:
        output.write((json.dumps(report, sort_keys=True, indent=2) + "\n").encode())


def main():
    from avsr import Recognizer
    from mac_adapter import export_projection

    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folds", type=float, choices=(0.0005, 0.001, 0.0015),
                        help="Run the selected rate only on the three training folds.")
    parser.add_argument("--epochs", type=int, choices=(2, 4), default=4)
    args = parser.parse_args()
    torch.set_num_threads(3)
    torch.set_num_interop_threads(1)
    os.environ["LIPSYNC_DATA"] = str(Path.home() / "Library/Application Support/LipSync/Learning")
    os.environ["LIPSYNC_MODEL"] = str(Path(__file__).resolve().parent / "models/vsr_trlrs2lrs3vox2avsp_base.pth")
    model = Recognizer(training=True)
    base, reserved = split(load_samples("parker"))
    seen = {v for _, v in base + reserved}
    excluded = {_phrase_key(t) for t, _ in base + reserved}
    if len(seen) != len(base + reserved) or len(excluded) != len(base + reserved):
        raise ValueError("Calibration slots must be distinct.")
    if args.folds:
        return check_folds(model, base, args.folds, args.epochs)
    active = model.adapter_for("parker")
    if active is None:
        raise ValueError("No compatible personal adapter.")
    training = [(model.labels(t), model.features(v)) for t, v in base]
    feedback = transfer_samples(model, base + reserved, training_samples("parker"))
    if len({_phrase_key(t) for t, _ in feedback}) < 3:
        raise ValueError("Too few independent feedback phrases.")

    started = time.perf_counter()
    results = []

    def report(stage, rows, adapter, **params):
        metrics = aggregate(model, rows, adapter)
        results.append(dict(stage=stage, elapsed=round(time.perf_counter()-started),
                            **metrics, **params))
        print(json.dumps(results[-1]), flush=True)
        return metrics["phrase_wer"], metrics["errors"]

    report("diagnostic", feedback, None, model="stock")
    report("diagnostic", feedback, active, model="active")
    trials = []
    for rate in (0.0005, 0.0015, 0.001):
        for epoch, adapter in fit(model, training, rate, 4):
            if epoch in (2, 4):
                metrics = report("transfer", feedback, adapter, rate=rate, epochs=epoch)
                trials.append((metrics, rate, epoch))
    _, rate, epochs = min(trials)
    print(json.dumps(dict(selected_rate=rate, selected_epochs=epochs)), flush=True)
    # Only the chosen configuration sees feedback during training. No correction
    # transcripts or visual features are written to disk.
    training.extend((model.labels(t), f) for t, f in feedback)
    for _, candidate in fit(model, training, rate, epochs):
        pass

    folder = Path(tempfile.mkdtemp(prefix="lipsync-projection-"))
    os.environ["LIPSYNC_DATA"] = str(folder)
    (folder / "candidate").mkdir()
    torch.save({"base_id": model.base_id, "weights": candidate.state_dict()}, folder / "candidate/adapter.pt")
    print("Private candidate", export_projection("candidate", folder / "projection.bin"), flush=True)

    test = [(t, model.features(v)) for t, v in reserved]
    for name, adapter in [("stock", None), ("active", active), ("candidate", candidate)]:
        report("validation", test, adapter, model=name)
    save_report(folder, results, rate, epochs)


if __name__ == "__main__":
    main()
