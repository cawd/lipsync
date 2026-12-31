"""Build a local Prime Evals bundle from public SoniSpeech or TaL predictions.

Run from the checkout with server/.venv/bin/python server/prime/eval_bundle.py
--data /tmp/ls-soni-test --predictions public.json --model 'Auto-AVSR stock'
--output /tmp/stock-eval. Supply a JSON list of {"id": "test_00200", "text": "..."}
rows produced from the 24 public clips only. No inference or upload occurs.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from cleanup import words
from train import word_errors

ENV_ID = "magical-test/lipsync-silent"
# Canonical JSON of the fixed public evaluation cohort from import-sonispeech.py --test.
PUBLIC_SHA256 = "f3cad8e1234efaedb69d85c556be3eab35a52c2905d5ca9364739faca4c85628"
TAL_SHA256 = "8ef43a821883bd61bfd39df6da056bd8283f22285e698706a588efb5ae41e6cb"
TAL_CREDIT = ("Ribeiro, Sanger, Zhang, Eshky, Wrench, Richmond and Renals (2021). "
              "TaL, The Tongue and Lips Corpus, https://doi.org/10.1109/SLT48900.2021.9383619. "
              "CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/. "
              "Silent lip video, 88x88 grayscale, 25 fps. Development split, 12 speakers.")
CREDIT = ("Ruidong Zhang, Jiacheng Liu, François Guimbretière, Cheng Zhang (2026). "
          "SoniSpeech, Cornell University Library, https://doi.org/10.7298/xjjr-9m85. "
          "CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/. "
          "Silent evaluation sessions 005, 008 and 011, timed video cropped to 88×88 at 25 fps.")


def load_inputs(data, predictions, tal=False):
    refs = json.loads((data / "manifest.json").read_text(encoding="utf-8"))
    canonical = json.dumps(refs, sort_keys=True, separators=(",", ":")).encode()
    if hashlib.sha256(canonical).hexdigest() != (TAL_SHA256 if tal else PUBLIC_SHA256):
        raise ValueError("Expected the exact public validation manifest for this environment.")
    expected = {row["id"] for row in refs}
    inputs = json.loads(predictions.read_text(encoding="utf-8"))
    if not isinstance(inputs, list) or len(inputs) != len(refs):
        raise ValueError("Expected one prediction for each public clip.")
    texts = {}
    for row in inputs:
        if not isinstance(row, dict) or set(row) != {"id", "text"}:
            raise ValueError("Predictions must contain only id and text.")
        key, text = row["id"], row["text"]
        if not isinstance(key, str) or key not in expected or key in texts:
            raise ValueError("Unexpected or repeated clip ID.")
        # Empty reads count as full deletions. No extra prediction metadata is copied.
        if not isinstance(text, str) or len(text) > 1024 or (text and not text.isprintable()):
            raise ValueError("Prediction must be a single transcript line.")
        texts[key] = text
    return refs, texts


def sample(index, row, text):
    clip, answer = row["id"], row["reference"]
    count = len(words(answer))
    errors = word_errors(answer, text)
    exact = float(errors == 0)
    accuracy = max(0.0, 1 - errors / count)
    prompt = f"Transcribe visual speech for clip {clip}. Return only the transcript."
    return dict(example_id=index, task="lipsync-silent", info={"clip_id": clip},
                prompt=[dict(role="user", content=prompt)],
                completion=[dict(role="assistant", content=text)],
                answer=answer, reward=accuracy, correct=bool(exact),
                metrics=dict(word_errors=errors, reference_words=count, wer=errors/count,
                             word_accuracy=accuracy, exact=exact))


def build(data, predictions, model, output, *, tal=False):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._ +()-]{0,119}", model):
        raise ValueError("Use a short display name for the evaluated model.")
    refs, texts = load_inputs(data, predictions, tal)
    results = [sample(i, row, texts[row["id"]]) for i, row in enumerate(refs)]
    if tal:
        for result in results:
            result["task"] = "lipsync-tal"
    count = len(results)
    errors = sum(r["metrics"]["word_errors"] for r in results)
    total = sum(r["metrics"]["reference_words"] for r in results)
    exact = sum(r["correct"] for r in results)
    # Prime extracts the avg_ prefix into evaluation metrics. Distinguish
    # word-weighted corpus WER from the arithmetic mean of clip-level WERs.
    meta = dict(env_id="magical-test/lipsync-tal" if tal else ENV_ID,
                model=model, num_examples=count, rollouts_per_example=1,
                source=TAL_CREDIT if tal else CREDIT, evaluation="Precomputed visual-only transcriptions",
                word_errors=errors, reference_words=total, exact_matches=int(exact),
                avg_corpus_wer=errors/total, avg_reward=sum(r["reward"] for r in results)/count,
                reward_version="word-accuracy-v2",
                **{"avg_" + k: sum(r["metrics"][k] for r in results)/count
                   for k in results[0]["metrics"]})
    if output.exists():
        raise FileExistsError("Choose a new output directory for this evaluation.")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        staging = Path(tmp) / "eval"
        staging.mkdir(mode=0o700)
        (staging / "metadata.json").write_text(json.dumps(meta, indent=2) + "\n")
        (staging / "results.jsonl").write_text("".join(json.dumps(r) + "\n" for r in results))
        staging.rename(output)
    return meta


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("data", "predictions", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--model", required=True)
    parser.add_argument("--tal", action="store_true", help="Use only the fixed TaL development cohort.")
    args = parser.parse_args()
    summary = build(args.data, args.predictions, args.model, args.output, tal=args.tal)
    print(f"{summary['num_examples']} public samples, {summary['word_errors']}/"
          f"{summary['reference_words']} word errors, {summary['exact_matches']} exact")
