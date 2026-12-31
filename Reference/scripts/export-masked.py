"""Convert the pinned Google BERT Mini weights from the CPU cleanup study.

    export CLEANUP_STUDY_DIR=/tmp/lipsync-study
    bash scripts/cleanup-study.sh --masked --prepare-only
    PYTHONPATH="$CLEANUP_STUDY_DIR/lib" server/.venv/bin/python -B scripts/export-masked.py \
        --source "$CLEANUP_STUDY_DIR" --output /tmp/ls5k/masked

Append --verify-corpus /tmp/ls-wild to check the Swift implementation against
the public CPU study and print score error, latency and word error counts.

Requires PyTorch and coremltools. No app data, corpus or network is used in
conversion. Google BERT Mini and its standard uncased vocabulary are Apache 2.0.
https://huggingface.co/google/bert_uncased_L-4_H-256_A-4
https://huggingface.co/google/bert_uncased_L-4_H-512_A-8
"""

import argparse
import hashlib
import os
from pathlib import Path
import shutil

import coremltools as ct
import numpy as np
from safetensors.torch import load_file
import torch
from torch.nn import functional as F


class MaskedBert(torch.nn.Module):
    """BERT MLM with one masked position per row and right padding."""

    def __init__(self, path):
        super().__init__()
        self.weights = load_file(str(path), device="cpu")

    def forward(self, ids, labels):
        w = self.weights

        def dense(x, key):
            return F.linear(x, w[key + ".weight"], w[key + ".bias"])

        def norm(x, key):
            return F.layer_norm(x, (256,), w[key + ".weight"], w[key + ".bias"], 1e-12)

        embedding = w["bert.embeddings.word_embeddings.weight"]
        positions = w["bert.embeddings.position_embeddings.weight"][:ids.size(1)]
        x = F.embedding(ids, embedding) + w["bert.embeddings.token_type_embeddings.weight"][0]
        x = norm(x + positions, "bert.embeddings.LayerNorm")
        padding = (ids == 0).float()[:, None, None, :] * -10000
        mask = (ids == 103).float().unsqueeze(-1)

        def heads(y):
            return y.reshape(ids.size(0), -1, 4, 64).transpose(1, 2)

        for i in range(4):
            p = f"bert.encoder.layer.{i}."
            k = heads(dense(x, p + "attention.self.key"))
            v = heads(dense(x, p + "attention.self.value"))
            if i == 3:
                # The final layer only needs one query per row. All keys
                # and values still include the full, untruncated context.
                x = (x * mask).sum(dim=1, keepdim=True)
            q = heads(dense(x, p + "attention.self.query"))
            attention = F.softmax((q @ k.transpose(-2, -1)) / 8 + padding, dim=-1)
            z = (attention @ v).transpose(1, 2).reshape_as(x)
            x = norm(x + dense(z, p + "attention.output.dense"), p + "attention.output.LayerNorm")
            z = F.gelu(dense(x, p + "intermediate.dense"))
            x = norm(x + dense(z, p + "output.dense"), p + "output.LayerNorm")

        # Run the large vocabulary projection only for each masked position.
        masked = x.squeeze(1)
        z = F.gelu(dense(masked, "cls.predictions.transform.dense"))
        z = norm(z, "cls.predictions.transform.LayerNorm")
        logits = F.linear(z, embedding, w["cls.predictions.bias"])
        shifted = logits - logits.amax(dim=1, keepdim=True)
        selected = shifted.gather(1, labels[:, None].long()).squeeze(1)
        return selected - shifted.exp().sum(dim=1).log()


def checked(path, digest):
    with path.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != digest:
            raise ValueError(f"Unexpected asset: {path.name}")
    return path


@torch.no_grad()
def export(source, output):
    torch.set_num_threads(1)
    vocab = checked(source / "vocab.txt", "07eced375cec144d27c900241f3e339478dec958f92fddbc551f295c992038a3")
    weights = checked(source / "masked.safetensors",
                      "a87bf8a95a0de735b9be59e3e00ad3ca365fcd331e0bc0265c8df44e4dbfb98a")
    model = MaskedBert(weights).eval()
    ids = torch.tensor([[101, 103, 102, 0], [101, 2003, 103, 102]], dtype=torch.int32)
    labels = torch.tensor([2003, 2100], dtype=torch.int32)
    # Some PyTorch builds expose trace only via the internal module.
    from torch.jit._trace import trace
    traced = trace(model, (ids, labels), check_trace=False)
    count = ct.RangeDim(1, 64, default=16)
    width = ct.RangeDim(3, 130, default=18)
    converted = ct.convert(
        traced, convert_to="mlprogram", compute_units=ct.ComputeUnit.CPU_ONLY,
        compute_precision=ct.precision.FLOAT32, minimum_deployment_target=ct.target.macOS14,
        inputs=[ct.TensorType(name="ids", shape=(count, width), dtype=np.int32),
                ct.TensorType(name="labels", shape=(count,), dtype=np.int32)],
        outputs=[ct.TensorType(name="logp", dtype=np.float32)],
    )
    converted.short_description = "BERT Mini converted for masked WordPiece pseudo-log-likelihood"
    converted.author = "Google BERT Mini, converted for LipSync"
    converted.license = "Apache-2.0"
    converted.user_defined_metadata["source"] = "google/bert_uncased_L-4_H-256_A-4"
    expected = model(ids, labels).numpy()
    actual = converted.predict({"ids": ids.numpy(), "labels": labels.numpy()})["logp"]
    np.testing.assert_allclose(actual, expected, atol=1e-3)
    output.mkdir(parents=True, exist_ok=True)
    converted.save(str(output / "LipMasked.mlpackage"))
    shutil.copyfile(vocab, output / "LipMasked.txt")
    print(f"Saved model and vocabulary to {output}")


# Compile just the production Swift file and a line-oriented driver. Only the
# private test process sees the public hypotheses and no text is written to disk.
DRIVER = r"""
import Foundation
let dir = URL(filePath: CommandLine.arguments[1])
let scorer = MaskedFluency(modelURL: dir.appending(path: "LipMasked.mlpackage"),
                            vocabularyURL: dir.appending(path: "LipMasked.txt"))!
let sample = ["How's the weather?", "A longer example of a simple message."]
let warm = try scorer.scores(sample)
DispatchQueue.concurrentPerform(iterations: 4) { _ in
    let concurrent = try! scorer.scores(sample)
    precondition(concurrent == warm)
}
precondition((try? scorer.scores([""])) == nil)
precondition((try? scorer.scores([String(repeating: "hi ", count: 129)])) == nil)
while let line = readLine() {
    let texts = try JSONDecoder().decode([String].self, from: Data(line.utf8))
    let scores = try scorer.scores(texts)
    let data = try JSONEncoder().encode(scores)
    FileHandle.standardOutput.write(data + Data([10]))
}
"""


def verify_swift(source, output, corpus):
    """Run the exact public cleanup study and compare scores to the Torch baseline."""
    import json
    import runpy
    import subprocess
    import tempfile

    root = Path(__file__).resolve().parents[1]
    study = runpy.run_path(str(root / "scripts/cleanup-study.py"))
    guard = study["Guard"]()
    study["self_check"](guard)
    batches = []

    class NativeScorer:
        def score(self, texts):
            proc.stdin.write(json.dumps(texts) + "\n")
            proc.stdin.flush()
            scores = json.loads(proc.stdout.readline())
            batches.append((texts, scores))
            return scores

    with tempfile.TemporaryDirectory(dir=output) as tmp:
        main = Path(tmp) / "main.swift"
        main.write_text(DRIVER)
        binary = Path(tmp) / "verify"
        subprocess.run(["xcrun", "swiftc", "-j1", "-O", root / "LipSyncApp/Decoding/MaskedFluency.swift",
                        main, "-o", binary], check=True)
        with subprocess.Popen([binary, output.resolve()], text=True, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as proc:
            native = NativeScorer()
            native.score(["hello"])
            native.score(["I've had café ice-cream.", "That's 1:30 pm!", "Check punctuation…"])
            for length in (64, 65, 128):
                native.score(["the " * length])
            for split in ("dev", "test"):
                print(f"Swift CPU scoring including IPC, {split}")
                rows = study["read_beams"](corpus, split)
                values = study["scores"](rows, native, guard)
                manifest = json.loads((corpus / "set" / split / "manifest.json").read_text())
                targets = {row["id"]: row["reference"] for row in manifest}
                study["report"](rows, targets, values, threshold=8)
        if proc.returncode:
            raise RuntimeError(f"Swift driver exited with status {proc.returncode}")

    reference = study["MaskedScorer"](source)
    errors = []
    for texts, actual in batches:
        expected = reference.score(texts)
        np.testing.assert_allclose(actual, expected, rtol=0, atol=0.003)
        errors.extend(abs(np.asarray(actual) - expected))
    print(f"{len(errors)} sentences, raw log score MAE {np.mean(errors):.6f}, max {max(errors):.6f}")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--verify-corpus", type=Path, help="Path to the public WildVSR study cache")
    args = parser.parse_args()
    export(args.source, args.output)
    if args.verify_corpus:
        verify_swift(args.source, args.output, args.verify_corpus)
