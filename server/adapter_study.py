"""Offline grouped comparison on the 18 *training* slots. No model writes.

The six existing validation phrases, corrections and active adapter are excluded.
Each fold trains a new adapter from stock. The app never sees these experiments.
"""
import argparse
import json
import os
import random
from pathlib import Path

import torch

from cleanup import words
from samples import validate_frames
from train import joint_loss, word_errors


def folds():
    # Three recordings per lighting block per four positions, skipping the
    # fourth position as in train.split. Each test fold spans every block.
    for fold in range(3):
        yield [i for i in range(24) if i % 4 < 3 and i % 4 != fold], list(range(fold, 24, 4))


def fit(model, samples, method):
    from avsr import ProjectionAdapter
    torch.manual_seed(42)
    rng = random.Random(42)
    modules = torch.nn.ModuleList()
    handles = []
    projection = None
    if method == "late-qv":
        for i in [10, 11]:
            layer = model.video.encoder.encoders[i].self_attn
            for linear in [layer.linear_q, layer.linear_v]:
                delta = ProjectionAdapter(linear, rank=4)
                modules.append(delta)
                handles.append(linear.register_forward_hook(
                    lambda _, inputs, out, delta=delta: out + delta(inputs[0])))
    elif method == "projection":
        projection = ProjectionAdapter(model.video.proj_encoder, rank=8)
        modules.append(projection)
    else:
        raise ValueError(method)
    optimizer = torch.optim.AdamW(modules.parameters(), lr=0.001)
    try:
        for _ in range(4):
            rng.shuffle(samples)
            for text, features in samples:
                optimizer.zero_grad(set_to_none=True)
                encoded = model.encode(features, projection)
                loss = joint_loss(model.video, encoded, model.labels(text))
                loss.backward()
                torch.nn.utils.clip_grad_norm_(modules.parameters(), 1, error_if_nonfinite=True)
                optimizer.step()
        return projection, handles
    except BaseException:
        for hook in handles:
            hook.remove()
        raise


def main():
    from avsr import Recognizer
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folder", type=Path, default=Path.home()/"Library/Application Support/LipSync/Learning/parker")
    args = parser.parse_args()
    os.environ["LIPSYNC_MODEL"] = str(Path(__file__).parent/"models/vsr_trlrs2lrs3vox2avsp_base.pth")
    torch.set_num_threads(3)
    model = Recognizer(training=True)
    clips = {}
    seen_text, seen_clips = set(), set()
    for i in range(24):
        if i % 4 == 3:
            continue
        text, pixels = (args.folder/f"{i:02d}.clip").read_bytes().split(b"\n", 1)
        validate_frames(pixels)
        phrase = text.decode()
        key = tuple(words(phrase))
        if not key or key in seen_text or pixels in seen_clips:
            raise ValueError("Duplicate or unlabeled calibration clip")
        seen_text.add(key)
        seen_clips.add(pixels)
        clips[i] = phrase, model.features(pixels)
    for fold, (train, test) in enumerate(folds()):
        for method in ["stock", "projection", "late-qv"]:
            adapter, hooks = (None, []) if method == "stock" else fit(model, [clips[j] for j in train], method)
            try:
                errors = total = exact = 0
                with torch.inference_mode():
                    for index in test:
                        target, features = clips[index]
                        beams = model.hypotheses(features, adapter)
                        e = word_errors(target, beams[0] if beams else "")
                        errors += e
                        exact += e == 0
                        total += len(words(target))
                print(json.dumps(dict(fold=fold, method=method, errors=errors, words=total, exact=exact)), flush=True)
            finally:
                for hook in hooks:
                    hook.remove()


if __name__ == "__main__":
    main()
