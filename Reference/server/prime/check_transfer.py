"""Mac only. Compare frozen Personal with exported readers on identical private holds.

No hold text or guesses are logged. Uses the original personal projection snapshot
and the installed Mac decoder. Do not send this study or its inputs to Prime.
"""
import argparse
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory

if __package__:
    from .replay_tuned import SERVER, decode, stage
else:
    from replay_tuned import SERVER, decode, stage
from cleanup import words
from light_study import ROOT, snapshot
from native_gate import APP, predictions
from samples import validate_frames
from train import word_errors


def assess(refs, baseline, readings):
    if not refs or len(refs) != len(baseline) or len(refs) != len(readings):
        raise ValueError("Missing paired observations")
    result = dict(clips=len(refs), words=0, personal=0, trial=0, clean=0, oracle=0,
                  personal_exact=0, trial_exact=0, improved=0, hurt=0, rescued=0)
    for ref, prior, (_, clean, *beams) in zip(refs, baseline, readings, strict=True):
        if not words(ref):
            raise ValueError("Missing reference")
        errors = [word_errors(ref, text) for text in beams or [""]]
        a, b = word_errors(ref, prior), errors[0]
        result["words"] += len(words(ref))
        result["personal"] += a
        result["trial"] += b
        result["clean"] += word_errors(ref, clean)
        result["oracle"] += min(errors)
        result["personal_exact"] += a == 0
        result["trial_exact"] += b == 0
        result["improved"] += b < a
        result["hurt"] += b > a
        result["rescued"] += a > 0 and b == 0
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models", nargs="+", type=Path)
    parser.add_argument("--projection", type=Path, default=SERVER / "data/eval5k/personal.bin")
    args = parser.parse_args()
    os.umask(0o077)
    os.environ["LIPSYNC_DATA"] = str(ROOT)
    (base, reserved, _, _, recent), feedback = snapshot()
    if len(reserved) != 6 or len(base) != 18 or len(feedback) != 14:
        raise ValueError("Original speaker split unavailable")
    with TemporaryDirectory(prefix="lipsync-paired-") as work:
        folder = Path(work)
        references = []
        for i, (phrase, frames) in enumerate(reserved + recent):
            validate_frames(frames)
            (folder / f"{i}.gray").write_bytes(frames)
            references.append(phrase)
        count = len(references)
        (folder / "manifest.json").write_text(json.dumps(
            [dict(id=str(i), reference="hidden") for i in range(count)]))
        prior = predictions(folder, args.projection, count)
        for model in args.models:
            with TemporaryDirectory(dir=work) as trial:
                executable, digest = stage(model, Path(trial), app=APP.parents[2])
                lines = decode(executable, folder, count)
            for group, subset in [("selection", slice(0, 6)), ("later", slice(6, None))]:
                if references[subset]:
                    report = assess(references[subset], prior[subset], lines[subset])
                    print(json.dumps(dict(sha256=digest, group=group, **report)), flush=True)


if __name__ == "__main__":
    main()
