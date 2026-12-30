"""Score public 25 Hz mouth crops with frozen USR 2.0 or FLARE, visual input only.

Pin https://github.com/ahaliassos/usr2 at e9e9c94e8d827efbb28e9a4b9d5d2d97a583b129.
From server/ with torch, numpy and six:
  python -Bu prime/usr2_eval.py --public-data-only --repo /work/usr2 \
      --checkpoint /work/huge.pth --data /work/dev --beam 10 --limit 8
  python -Bu prime/usr2_eval.py --public-data-only --model flare-large --data /work/dev
FLARE uses the verified weight location in flare_eval.py. No references, file
names, guesses or full-face images are emitted. Limit takes a manifest prefix.
"""
import argparse
import hashlib
import json
import logging
from pathlib import Path
import re
import sys
import time
from types import SimpleNamespace

import torch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from evaluate import ft, words, word_errors
from samples import FRAME_BYTES, validate_frames

# conf/model/backbone/resnet_transformer_{size}.yaml in the pinned USR 2.0 source.
SIZES = {"huge": (1280, 16, 32, 9), "large": (1024, 16, 24, 9), "baseplus": (768, 12, 12, 6)}
VOCAB_SHA = "ead1469024d34194e1c7abfe2ca0457f06d5afee78267af2a0cbdea946f359f4"


def read_inputs(root, limit):
    root = ft.public_path(root)
    manifest = root / "manifest.json"
    if manifest.is_symlink():
        raise ValueError("Linked manifest")
    entries = json.loads(manifest.read_bytes())
    if not isinstance(entries, list) or not entries or (limit is not None and not 1 <= limit <= len(entries)):
        raise ValueError("Expected a nonempty manifest covering the requested limit")
    ids, seen, digest = set(), set(), hashlib.sha256()
    clips = []
    for index, entry in enumerate(entries[:limit]):
        key, ref = entry.get("id"), entry.get("reference")
        if (not isinstance(key, str) or not re.fullmatch(r"[a-zA-Z0-9_.-]+", key) or key in ids
                or not isinstance(ref, str) or not any(c.isalpha() for c in ref)):
            raise ValueError(f"Invalid public example at index {index}")
        ids.add(key)
        path = root / (key + ".gray")
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 375 * FRAME_BYTES:
            raise ValueError(f"Invalid public clip at index {index}")
        clip = path.read_bytes()
        validate_frames(clip)
        fingerprint = hashlib.sha256(clip).digest()
        if fingerprint in seen:
            raise ValueError(f"Duplicate public clip at index {index}")
        seen.add(fingerprint)
        digest.update(fingerprint + hashlib.sha256(ref.encode()).digest())
        clips.append((path, fingerprint, ref))
    return clips, digest.hexdigest()


def visual_input(raw, device):
    x = torch.frombuffer(bytearray(raw), dtype=torch.uint8).view(1, -1, 88, 88)
    return (x.to(device, dtype=torch.float32) / 255 - .421) / .165


def load_usr(repo, checkpoint, size, beam, device):
    # Equivalent to demo.py's video-only branch without face detection or AV imports.
    repo = repo.resolve()
    if hashlib.sha256((repo / "utils/labels/unigram1000_units.txt").read_bytes()).hexdigest() != VOCAB_SHA:
        raise ValueError("Expected USR 2.0 unigram vocabulary")
    sys.path.insert(0, str(repo))
    from espnet.asr.asr_utils import parse_hypothesis
    from espnet.nets.batch_beam_search import BatchBeamSearch
    from espnet.nets.pytorch_backend.e2e_asr_transformer import E2E
    from espnet.nets.scorers.length_bonus import LengthBonus
    from utils.utils import UNIGRAM1000_LIST as tokens

    width, heads, enc, dec = SIZES[size]
    args = SimpleNamespace(idim=512, adim=width, aheads=heads, eunits=4*width, elayers=enc,
                           ddim=width, dheads=heads, dunits=4*width, dlayers=dec, gamma_init=.1)
    state = torch.load(checkpoint, map_location="cpu", weights_only=True)
    state = {key.removeprefix("_orig_mod."): value for key, value in state.items()}
    if any(key.startswith("model.backbone.") for key in state):
        state = {key.removeprefix("model.backbone."): value for key, value in state.items()
                 if key.startswith("model.backbone.")}
    # Avoid a second 7.6 GB CPU copy while loading the Huge model.
    with torch.device(device):
        model = E2E(len(tokens), args)
    model.load_state_dict(state, strict=True)
    del state
    model.eval()
    search = BatchBeamSearch(
        beam_size=beam, vocab_size=len(tokens), token_list=tokens,
        weights=dict(decoder=.9, ctc=.1, length_bonus=0.),
        scorers=dict(**model.scorers(), length_bonus=LengthBonus(len(tokens))),
        sos=len(tokens)-1, eos=len(tokens)-1, pre_beam_score_key="decoder",
    ).to(device).eval()

    def predict(raw):
        features = model.encoder(xs_v=visual_input(raw, device))
        hyps = search(x=features.squeeze(0), modality="v", maxlenratio=1., minlenratio=0.)
        return [parse_hypothesis(h.asdict(), tokens)[0].replace("<eos>", "").replace("▁", " ").strip()
                for h in hyps[:3]]
    return predict


def load_flare(size, beam, device):
    from flare_eval import Flare
    model = Flare(size)
    model.w = {k: v.to(device) for k, v in model.w.items()}

    def predict(raw):
        with torch.device(device):
            return model.hypotheses(raw, beam)
    return predict


@torch.inference_mode()
def score(clips, predict):
    started = time.monotonic()
    errors = exact = total = best3 = empty = 0
    for index, (path, fingerprint, ref) in enumerate(clips, 1):
        raw = path.read_bytes()
        if hashlib.sha256(raw).digest() != fingerprint:
            raise ValueError("Input changed after verification")
        guesses = predict(raw)[:3]
        distances = [word_errors(ref, text) for text in guesses or [""]]
        total += len(words(ref))
        errors += distances[0]
        best3 += min(distances)
        exact += int(distances[0] == 0)
        empty += int(not guesses or not words(guesses[0]))
        yield dict(event="done" if index == len(clips) else "progress", clips=index, words=total,
                   errors=errors, wer=errors/total, exact=exact, best3=best3, empty=empty,
                   seconds=round(time.monotonic()-started, 3))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--public-data-only", required=True, action="store_true")
    p.add_argument("--data", type=Path, required=True)
    p.add_argument("--repo", type=Path)
    p.add_argument("--checkpoint", type=Path)
    p.add_argument("--model", choices=[*SIZES, "flare-large", "flare-base"], default="huge")
    p.add_argument("--limit", type=int)
    p.add_argument("--beam", type=int, default=10)
    p.add_argument("--device", choices=["cuda", "cpu"], default="cuda")
    args = p.parse_args()
    if not 1 <= args.beam <= 64:
        p.error("Use beam width 1 to 64")
    if args.model in SIZES and (not args.repo or not args.checkpoint):
        p.error("USR 2.0 requires --repo and --checkpoint")
    if args.model not in SIZES and (args.repo or args.checkpoint):
        p.error("FLARE uses flare_eval.py's pinned release")
    if args.device == "cuda" and not torch.cuda.is_available():
        p.error("No CUDA")
    logging.disable(logging.INFO)
    torch.set_num_threads(1)
    torch.manual_seed(42)
    clips, digest = read_inputs(args.data, args.limit)
    print(json.dumps(dict(event="ready", model=args.model, beam=args.beam, clips=len(clips),
                          dataset_sha256=digest)), flush=True)
    if args.model in SIZES:
        predict = load_usr(args.repo, args.checkpoint, args.model, args.beam, args.device)
    else:
        predict = load_flare(args.model.split("-")[1], args.beam, args.device)
    for record in score(clips, predict):
        print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
