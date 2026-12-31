"""Run from server/ with .venv/bin/python -B -m pytest prime/export_lm_test.py.

To include the frozen-weight comparison, compile EnglishLanguageModel.swift and
Tests/Mac/EnglishLanguageModelChecks.swift against the Mac target's MLX objects
and point LIPSYNC_LM_CHECK at the resulting executable. Run export_lm.py first.
"""
import json
import os
import subprocess

import pytest

torch = pytest.importorskip("torch")
from prime import export_lm as native


@pytest.fixture
def tiny():
    with torch.random.fork_rng(devices=[]):
        torch.manual_seed(23)
        return native.lm_fusion.EnglishLM(vocab=15, embedding=5, dim=12, heads=3, hidden=17, layers=2).eval()


def test_folded_inputs_and_fused_projections(tiny):
    result = native.parameters(tiny)
    assert len(result) == 5 + 12 * 2
    assert all(t.dtype == torch.float16 and t.is_contiguous() for t in result.values())
    assert torch.equal(result["embedding"], tiny.encoder.embed(tiny.embed(torch.arange(15))).half())
    for i, block in enumerate(tiny.encoder.encoders):
        for field in ("weight", "bias"):
            entries = result[f"layers.{i}.qkv.{field}"].chunk(3)
            for projection, value in zip("qkv", entries, strict=True):
                assert torch.equal(value, getattr(block.self_attn["linear_" + projection], field).half())
    with torch.no_grad():
        tiny.decoder.weight[0, 0] = 70_000
    with pytest.raises(ValueError, match="Nonfinite FP16"):
        native.parameters(tiny)


def test_export_checks_archive_before_loading_and_preserves_prior_file(tmp_path, monkeypatch):
    source, dest = tmp_path / "lm.zip", tmp_path / "English.safetensors"
    source.write_bytes(b"wrong data")
    dest.write_bytes(b"existing")
    monkeypatch.setattr(native.lm_fusion, "ARCHIVE_SIZE", source.stat().st_size)
    monkeypatch.setattr(torch, "load", lambda *a, **k: pytest.fail("Unverified weights loaded"))
    with pytest.raises(ValueError, match="archive digest"):
        native.export(source, dest)
    link = tmp_path / "link.safetensors"
    link.symlink_to(dest)
    with pytest.raises(ValueError, match="destination"):
        native.export(source, link)
    assert dest.read_bytes() == b"existing"


@pytest.mark.skipif("LIPSYNC_LM_CHECK" not in os.environ, reason="Requires the isolated Mac MLX checker")
@torch.inference_mode()
def test_six_row_ancestry_and_all_native_scores():
    import numpy as np

    root = native.ROOT.resolve()
    model = native.lm_fusion.load_lm(root / "lm_en_subword.zip")
    rows, state = [[5048] for _ in range(6)], None
    inputs, expected = [], []
    for i in range(10):
        outputs, state = model(torch.tensor([row[-1] for row in rows]), state)
        inputs.append(rows)
        expected.append(outputs)
        # The final row is padding. Other children share a parent but diverge.
        parents = [2, 0, 2, 4, 3, 2] if i % 2 == 0 else [4, 3, 1, 1, 0, 4]
        tokens = [3571, 4876, 2176, 4575, 1059, 3571] if i % 2 == 0 else [2461, 103, 52, 3856, 411, 2461]
        rows = [rows[parent] + [token] for parent, token in zip(parents, tokens, strict=True)]
        state = [kv[parents] for kv in state]
    result = subprocess.run([os.environ["LIPSYNC_LM_CHECK"], root / "English.safetensors"],
                            input=json.dumps(inputs).encode(), stdout=subprocess.PIPE, check=True, timeout=60)
    reference = torch.stack(expected).numpy()
    scores = np.frombuffer(result.stdout, np.float32).reshape(reference.shape)
    np.testing.assert_allclose(np.exp(scores).sum(axis=-1), 1.0, atol=2e-6, rtol=0)
    np.testing.assert_array_equal(scores[:, 0], scores[:, -1])
    np.testing.assert_array_equal(scores.argmax(axis=-1), reference.argmax(axis=-1))
    error = np.abs(scores - reference)
    assert error.mean() < .015 and error.max() < .12
