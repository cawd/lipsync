"""Private, CPU-only Mac experiment. Run locally from server/ with
    nice -n 15 .venv/bin/python -B local_encoder_study.py

With --personal-lighting, keep the frozen personal projection and vary training exposures.
With --word-risk .25, add expected word error to the loss after the first epoch.
No evaluation or deployment. Only the 6-bit candidate
persists in an owner-only temporary directory. Treat that file as private.
"""
import os
import random
import signal
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace

EPOCHS, BATCH, LR, SEED = 3, 4, 6e-6, 42


def training_rows():
    from light_study import snapshot
    from train import _phrase_key

    (base, held, _, _, recent), original = snapshot()
    if (len(base), len(original), len(held), len(recent)) != (18, 14, 6, 2):
        raise ValueError("Unexpected cohort sizes. Refusing to change the training split.")
    rows = base + original
    excluded = held + recent
    if ({v for _, v in rows} & {v for _, v in excluded}
            or {_phrase_key(t) for t, _ in rows} & {_phrase_key(t) for t, _ in excluded}):
        raise ValueError("Reserved cohort overlaps the training cohort")
    return rows


def train(checkpoint, start, personal_lighting=False, word_risk=0.):
    import hashlib
    import torch
    from avsr import Recognizer
    from light_study import ROOT
    from prime.export_tuned import BASE, BASE_SHA256
    from prime.finetune import configure, joint_loss
    from train import _fits_ctc

    torch.set_num_threads(2)
    torch.set_num_interop_threads(1)
    torch.manual_seed(SEED)
    rng = random.Random(SEED)
    os.environ["LIPSYNC_DATA"] = str(ROOT)
    os.environ["LIPSYNC_MODEL"] = str(BASE)
    with BASE.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != BASE_SHA256:
            raise ValueError("Stock model changed")
    rows = training_rows()
    print("Training 32 clips, excluding 8 reserved clips.", flush=True)
    model = Recognizer(training=True)
    layers = list(range(12))
    params = configure(model.video, SimpleNamespace(layers=layers, train_projection=False))
    if personal_lighting:
        from light_study import relight, TRAIN_LIGHTS
        # Pin the earlier projection and split. Leave the normalization values
        # used for the Mac reader fingerprint intact.
        projection = (ROOT/"projection.bin").read_bytes()
        frozen = Path(__file__).resolve().parent/"data/eval5k/personal.bin"
        if (len(projection) != 72+768*512*2 or not projection.startswith(b"LSPROJ1\0")
                or not frozen.exists() or frozen.read_bytes() != projection):
            raise ValueError("This study requires the personal projection frozen for the paired evaluation.")
        with torch.no_grad():
            values = torch.frombuffer(bytearray(projection[72:]),dtype=torch.float16)
            model.video.proj_encoder.weight.copy_(values.reshape(768,512))
        model.video.encoder.after_norm.requires_grad_(False)
        params = {k:p for k,p in params.items() if p.requires_grad}
    rate = 4e-6 if personal_lighting else LR
    optimizer = torch.optim.AdamW(params.values(), lr=rate, foreach=False)
    # The frontend is frozen. Extract once per unpadded recording, in memory.
    records = []
    for i,(text, frames) in enumerate(rows):
        x, y = model.features(frames)[0], model.labels(text)
        if not _fits_ctc(y, len(x)):
            raise ValueError("A training clip cannot be aligned")
        alt = model.features(relight(frames, TRAIN_LIGHTS[1+i%3]))[0] if personal_lighting else x
        records.append((x, alt, y))
    del rows
    print(f"Frontend ready at {time.monotonic()-start:.1f}s.", flush=True)
    for epoch in range(1, EPOCHS + 1):
        # Shuffle within neighboring length buckets to limit padding cost.
        records.sort(key=lambda row: len(row[0]))
        batches = []
        for i in range(0, len(records), 2 * BATCH):
            group = records[i:i + 2 * BATCH]
            rng.shuffle(group)
            batches.extend((group[:BATCH], group[BATCH:]))
        rng.shuffle(batches)
        for step, batch in enumerate(batches, 1):
            optimizer.zero_grad(set_to_none=True)
            chosen = [(alt if epoch == 2 else x, y) for x,alt,y in batch]
            loss = joint_loss(model.video, chosen, word_risk=word_risk if epoch > 1 else 0.,
                              tokens=model.tokens)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(params.values(), 1., error_if_nonfinite=True)
            optimizer.step()
            if step in (1, 4, len(batches)):
                print(f"Epoch {epoch}/{EPOCHS}, step {step}/{len(batches)}, "
                      f"elapsed {time.monotonic()-start:.1f}s", flush=True)
    if personal_lighting:
        params["proj_encoder.weight"] = model.video.proj_encoder.weight
    torch.save(dict(version=1, base_sha256=BASE_SHA256, layers=layers, epoch=EPOCHS,
                    lr=rate, batch_size=BATCH, seed=SEED, train_projection=False, word_risk=word_risk,
                    complete=True, weights={k: p.detach() for k, p in params.items()}), checkpoint)


def main():
    import argparse
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--personal-lighting",action="store_true")
    cli.add_argument("--word-risk", type=float, default=0.,
                     help="Expected word-error loss weight for epochs 2 and 3 (default 0)")
    args = cli.parse_args()
    if not 0 <= args.word_risk <= 2:
        cli.error("--word-risk must be between 0 and 2")
    os.umask(0o077)
    if os.getpriority(os.PRIO_PROCESS, 0) < 15:
        os.setpriority(os.PRIO_PROCESS, 0, 15)
    for key in ("OMP_NUM_THREADS", "VECLIB_MAXIMUM_THREADS", "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS"):
        os.environ[key] = "2"
    os.environ["AUTO_AVSR_ROOT"] = str(Path(__file__).resolve().parent / "vendor/auto_avsr")
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(12 * 60)
    start = time.monotonic()
    output = Path(tempfile.mkdtemp(prefix="lipsync-local-encoder-", dir="/private/tmp"))
    with tempfile.TemporaryDirectory(dir=output) as work:
        checkpoint = Path(work) / "private.pt"
        train(checkpoint, start, args.personal_lighting, args.word_risk)
        import gc
        gc.collect()
        import mlx.core as mx
        from prime.export_tuned import export
        mx.set_default_device(mx.cpu)
        export(checkpoint, output / "MacReader.safetensors")
    signal.alarm(0)
    print(f"Private export {output}",flush=True)
    print(f"Finished in {time.monotonic()-start:.1f}s.", flush=True)


def timeout(*_):
    raise TimeoutError("Local experiment exceeded its time budget")


if __name__ == "__main__":
    main()
