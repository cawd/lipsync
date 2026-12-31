"""Replay the same holds through both Qwen precisions and both crop methods."""
import argparse
import gc
import json
import os
from pathlib import Path
import tempfile
from time import perf_counter

import numpy as np
from evaluate import Score, latency, load_manifest, read_clip, word_errors, words
from runner import Reader, motion_gate


def compare(rows, read, predict, sync):
    # Use every mesh hold for the precision comparison. Report alignment
    # separately, on a matched subset with both methods present at every time.
    names = ("mesh_all", "mesh_paired", "rgb_paired")
    raw = {key: Score() for key in names}
    gated = {key: Score() for key in names}
    times = {key: [] for key in names}
    errors = {key: {} for key in names}
    coverage = dict(frames=0, fresh_rgb=0, held_rgb=0, missing_rgb=0, depth_support=0)
    for i, row in enumerate(rows):
        lips, face, rgb_lips, rgb_face, flags = read(row)
        state = flags & 3
        coverage["frames"] += len(flags)
        for j, key in enumerate(("missing_rgb", "fresh_rgb", "held_rgb")):
            coverage[key] += int((state == j).sum())
        coverage["depth_support"] += int(((flags & 4) != 0).sum())
        methods = [(lips, face, ["mesh_all"])]
        if state.all():
            methods[0][2].append("mesh_paired")
            methods.append((rgb_lips, rgb_face, ["rgb_paired"]))
        if i % 2:
            methods.reverse()
        for mouth, head, keys in methods:
            allow = motion_gate(mouth)
            sync()
            start = perf_counter()
            result = predict(mouth, head)
            sync()
            ms = (perf_counter() - start) * 1000
            output = result if allow else ""
            for key in keys:
                raw[key].add(row, result)
                gated[key].add(row, output)
                if row["mode"] == "silent":
                    errors[key][row["id"]] = word_errors(words(row["reference"]), words(output))
                    times[key].append(ms)
    return dict(coverage=coverage, **{
        k: dict(raw=raw[k].result(), gated=gated[k].result(), word_edits=errors[k],
                latency_ms=latency(times[k]) if times[k] else None) for k in names})


def refined(rows, clips, reader):
    score, errors, times = Score(), {}, []
    for row in rows:
        start = perf_counter()
        text = reader.transcribe(*clips[row["id"]][:2], refine=True)
        elapsed = (perf_counter() - start) * 1000
        score.add(row, text)
        if row["mode"] == "silent":
            times.append(elapsed)
            errors[row["id"]] = word_errors(words(row["reference"]), words(text))
    return dict(gated=score.result(), word_edits=errors, latency_ms=latency(times) if times else None)


def score(manifest: Path, models: Path):
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", TOKENIZERS_PARALLELISM="false")
    rows = load_manifest(manifest)
    if any(not (manifest.parent / row["clip"]).is_file() for row in rows):
        raise ValueError("Finish all holds first")
    # Read each file once. Only image arrays reach the visual recognizer.
    clips = {r["id"]: read_clip(manifest.parent / r["clip"], paired=True) for r in rows}
    import mlx.core as mx
    report = {"beam": 3, "holds": len(rows)}
    warm = np.full((25, 88, 88), 127, dtype=np.uint8)
    for bits in (4, 8):
        reader = Reader(models, bits, 3)
        def predict(lips, face):
            return reader.decoder.decode(reader.visual.encode(lips, face), beam=3)
        predict(warm, warm)
        report[str(bits)] = compare(rows, lambda row: clips[row["id"]], predict, mx.synchronize)
        if bits == 4:
            report["4"]["refined"] = refined(rows, clips, reader)
        del predict, reader
        gc.collect()
        mx.clear_cache()
    return report


def summarize(report):
    def rate(score):
        if not score["reference_words"]:
            return "n/a"
        return f'{score["wer_pct"]:.1f}%'
    def summary(label, score):
        idle = f'   ·   {score["idle_emissions"]}/{score["idle"]} idle outputs' if score["idle"] else ""
        return f'{label}   {rate(score)} word error   ·   {score["exact"]}/{score["silent"]} exact{idle}'

    lines = []
    if "refined" in report["4"]:
        lines.append(summary("4-bit two passes", report["4"]["refined"]["gated"]))
    for bits in ("4", "8"):
        item = report[bits]
        overall = item["mesh_all"]["gated"]
        mesh, rgb = item["mesh_paired"]["gated"], item["rgb_paired"]["gated"]
        lines.append(summary(f'{bits}-bit one pass', overall))
        if mesh["silent"]:
            lines.append(f'Matched {mesh["silent"]} phrases   ·   Mesh {rate(mesh)}   ·   RGB {rate(rgb)}')
        else:
            lines.append("No complete RGB comparison available")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("--models", type=Path, default=Path(__file__).resolve().parent / "models")
    args = parser.parse_args()
    results = score(args.manifest, args.models)
    # Store scores only. No hypotheses, audio or image paths in the report.
    with tempfile.NamedTemporaryFile(mode="w", dir=args.manifest.parent, delete=False) as handle:
        json.dump(results, handle, indent=2)
    output = "comparison.json" if args.manifest.name == "manifest.jsonl" else args.manifest.stem + "-comparison.json"
    os.replace(handle.name, args.manifest.with_name(output))
    print(summarize(results))


if __name__ == "__main__":
    main()
