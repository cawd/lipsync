"""CPU smoke test. Only generated pixels and a local stock checkpoint are used."""

import json
from pathlib import Path
import random
import subprocess
import sys
from tempfile import TemporaryDirectory

import torch

from distill import SERVER, dataset, greedy, load_student, outputs, project


def main():
    base = SERVER / "models/vsr_trlrs2lrs3vox2avsp_base.pth"
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        rng = random.Random(2026)
        rows = []
        for i, text in enumerate(("yes", "hello", "no")):
            path = root / f"{i}.gray"
            path.write_bytes(rng.randbytes(88 * 88 * (12 + i)))
            rows.append(dict(path=path.name, text=text, license="synthetic test", speaker=f"actor-{i}",
                             split="train" if i < 2 else "heldout"))
        manifest = root / "manifest.jsonl"
        manifest.write_text("\n".join(map(json.dumps, rows)))
        command = [sys.executable, "-B", str(SERVER / "prime/distill.py"), "--base", str(base),
                   "--manifest", str(manifest), "--layers", "2", "--out", str(root / "run")]
        refused = subprocess.run(command, capture_output=True, text=True)
        assert refused.returncode == 2 and "--confirm-licensed-nonpersonal" in refused.stderr
        subprocess.run(command + ["--confirm-licensed-nonpersonal"], check=True)
        metrics = json.loads((root / "run/metrics.json").read_text())
        assert metrics["clips"] == {"train": 2, "heldout": 1} and metrics["words"] == 1
        torch.set_num_threads(4)
        student, tokens = load_student(root / "run/student.pt")
        with torch.no_grad():
            _, logits = outputs(student, project(student, path.read_bytes(), "cpu"))
        assert logits.shape == (1, 14, len(tokens)) and torch.isfinite(logits).all()
        assert isinstance(greedy(logits, tokens), str)
        for field in ("speaker", "path"):
            changed = [*rows[:-1], dict(rows[-1], **{field: rows[0][field]})]
            manifest.write_text("\n".join(map(json.dumps, changed)))
            try:
                dataset(manifest)
            except ValueError:
                continue
            raise AssertionError(f"Accepted overlapping {field}")
        print("Synthetic training, evaluation, checkpoint reload and split checks passed.")


if __name__ == "__main__":
    main()
