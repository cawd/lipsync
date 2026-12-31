"""No user recordings or network requests. Optional numerical test uses local weights."""
import importlib.util
import json
from pathlib import Path

import numpy as np
import pytest

from evaluate import compare, load_manifest, prompts, read_clip, save_clip, score, word_errors, words


def test_offline_manifest_and_clip(tmp_path):
    path = tmp_path / "pilot" / "manifest.jsonl"
    prompts(path)
    rows = load_manifest(path)
    assert [r["mode"] for r in rows] == ["silent"] * 30 + ["idle"] * 10
    assert len({r["reference"] for r in rows[:30]}) == 30
    assert all(r["reference"] == "" for r in rows[30:])
    with pytest.raises(FileExistsError):
        prompts(path)

    frames = np.random.default_rng(4).integers(256, size=(10, 2, 88, 88), dtype=np.uint8)
    save_clip(path, rows[0], frames[:, 1], frames[:, 0])
    clip = path.parent / "s01.npz"
    assert clip.stat().st_mode & 0o077 == 0
    lips, face = read_clip(clip)
    np.testing.assert_array_equal(lips, frames[:, 1])
    np.testing.assert_array_equal(face, frames[:, 0])
    with pytest.raises(FileExistsError):
        save_clip(path, rows[0], face, lips)
    with pytest.raises(FileExistsError):
        prompts(path.with_name("new.jsonl"))
    with pytest.raises(ValueError, match="39 remaining"):
        score(path, tmp_path, 4)


def test_offline_study_resumes_after_duplicate_and_incomplete_inputs(tmp_path):
    """Use synthetic, distinguishable camera pairs for an offline report."""
    manifest = tmp_path / "manifest.jsonl"
    prompts(manifest)
    rows = load_manifest(manifest)

    def add(i, marker=None, length=10):
        lips = np.full((length, 88, 88), i if marker is None else marker, np.uint8)
        save_clip(manifest, rows[i], lips, lips + 100)

    for i in range(14):
        add(i)
    with pytest.raises(FileExistsError):
        add(13, marker=90)
    assert len(list(tmp_path.glob("*.npz"))) == 14
    for i in range(14, 30):
        add(i)
    with pytest.raises(ValueError):
        add(30, length=9)
    assert not (tmp_path / "i01.npz").exists()
    for i in range(30, 40):
        add(i)
    assert {p.name for p in tmp_path.iterdir()} == {manifest.name, *(r["clip"] for r in rows)}

    for i, row in enumerate(rows):
        lips, face = read_clip(tmp_path / row["clip"])
        assert np.all(lips == i) and np.all(face == i + 100)
        assert row["reference"] == (row["instruction"] if i < 30 else "")
    report = compare(rows, lambda row: read_clip(tmp_path / row["clip"]),
                     {"mock": lambda lips, face: ""}, lambda lips: True, lambda: None)
    metrics = report["readers"]["mock"]["raw"]
    assert metrics["silent"] == metrics["abstentions"] == 30 and metrics["wer_pct"] == 100
    assert metrics["idle"] == 10 and metrics["idle_emissions"] == 0


def test_offline_clips_require_a_manifest_row(tmp_path):
    manifest = tmp_path / "manifest.jsonl"
    prompts(manifest)
    dummy = np.zeros((10, 88, 88), np.uint8)
    with pytest.raises(ValueError, match="Unknown"):
        save_clip(manifest, {"id": "missing"}, dummy, dummy)
    assert list(tmp_path.iterdir()) == [manifest]


def test_reject_malformed_clips(tmp_path):
    valid = np.zeros((12, 88, 88), np.uint8)
    for other in (valid[:9], valid[:-1], valid.astype(np.float32), valid[:, :, :-1]):
        np.savez(tmp_path / "test.npz", lips=valid, face=other, fps=25)
        with pytest.raises(ValueError):
            read_clip(tmp_path / "test.npz")
    np.savez(tmp_path / "test.npz", lips=valid, face=valid, fps=30)
    with pytest.raises(ValueError, match="25 Hz"):
        read_clip(tmp_path / "test.npz")


def test_reject_bad_study_rows(tmp_path):
    path = tmp_path / "study.jsonl"
    prompts(path)
    row = load_manifest(path)[0]
    for bad in (dict(row, clip="../bad.npz"), dict(row, mode="idle"), dict(row, reference=""),
                dict(row, id="S01", clip="S01.npz")):
        path.write_text(json.dumps(row) + "\n" + json.dumps(bad))
        with pytest.raises(ValueError):
            load_manifest(path)


def test_measurement_keeps_abstentions_and_idle_failures():
    assert word_errors(words("Take the first right"), words("take the first left now")) == 2
    rows = [
        dict(mode="silent", reference="MEET at five!"),
        dict(mode="silent", reference="please wait"),
        dict(mode="idle", reference=""),
    ]
    calls = []

    def reader(lips, face):
        assert face == lips + 100
        calls.append(lips)
        return ["Meet at five.", "", "invented words"][lips]

    def read(row):
        i = rows.index(row)
        return i, 100 + i

    report = compare(rows, read, dict(a=reader, b=reader, c=reader), lambda i: i == 1, lambda: None)
    assert len(calls) == 9
    assert report["motion_gate_rejections"] == {"silent": 1, "idle": 1}
    for result in report["readers"].values():
        raw, gated = result["raw"], result["gated"]
        assert raw["wer_pct"] == 40 and raw["reference_words"] == 5
        assert raw["abstentions"] == 1 and raw["exact_pct"] == 50
        assert raw["idle_emissions"] == 1 and raw["idle_emission_pct"] == 100
        assert gated["abstentions"] == 2 and gated["wer_pct"] == 100 and gated["idle_emissions"] == 0
        assert result["encode_decode"]["n"] == 3
    assert "invented words" not in json.dumps(report)


def test_plain_matches_reference_with_branching():
    """Check incremental MLX logits against full-prefix CPU on a duplicated beam."""
    here = Path(__file__).resolve().parent
    weights = here / "models" / "visual.safetensors"
    reference = here.parent / "Reference" / "server" / "flare_eval.py"
    if not weights.exists() or not reference.exists():
        pytest.skip("Requires prepared FLARE weights and Reference source")
    torch = pytest.importorskip("torch")
    import mlx.core as mx
    from plain import Plain

    spec = importlib.util.spec_from_file_location("flare_eval", reference)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    plain = Plain(weights)
    cpu = module.Flare.__new__(module.Flare)
    cpu.w = {"decoder." + k: torch.tensor(np.asarray(v), dtype=torch.float32) for k, v in plain.w.items()}
    x = np.random.default_rng(45).normal(size=(13, 768)).astype(np.float16)
    features = mx.array(x)
    context = [plain._kv(features[None], f"layers.{i}.encoder_attn") for i in range(6)]
    memory = torch.from_numpy(x).float()
    expected_context = [tuple(cpu.linear(memory, f"decoder.layers.{i}.encoder_attn.{c}_proj")
                              .view(1, len(x), 4, -1).transpose(1, 2) for c in "kv") for i in range(6)]
    cache = [None] * 6
    for step, (parents, tokens) in enumerate([([0], [2]), ([0, 0], [71, 94]), ([1, 0], [65, 10])]):
        if step:
            paths = [paths[p] + [token] for p, token in zip(parents, tokens)]
            indices = mx.array(parents)
            cache = [(k[indices], v[indices]) for k, v in cache]
        else:
            paths = [[2]]
        expected = cpu.next_token(torch.tensor(paths), expected_context).numpy()
        actual = np.asarray(plain._step(tokens, step, context, cache))
        np.testing.assert_allclose(actual, expected, atol=.06, rtol=.01)
    assert isinstance(plain.decode(features), str)
