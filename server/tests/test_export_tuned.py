"""Unit tests need only torch. Set LIPSYNC_EXPORT_SMOKE=1 for the full Mac export."""
import hashlib
import os

import pytest

torch = pytest.importorskip("torch")
from prime import export_tuned as tuned


def tiny_video():
    nn = torch.nn
    return nn.ModuleDict({
        "proj_encoder": nn.Linear(2, 4),
        "encoder": nn.ModuleDict({
            "encoders": nn.ModuleList([nn.BatchNorm1d(4)]),
            "after_norm": nn.LayerNorm(4),
        }),
        "frontend": nn.Linear(3, 2),
        "ctc": nn.Linear(4, 5),
        "decoder": nn.Linear(4, 5),
    })


def test_full_parameter_replacements_and_base_identity(tmp_path, monkeypatch):
    video = tiny_video()
    previous = {key: value.clone() for key, value in video.state_dict().items()}
    base, checkpoint = tmp_path / "base.pth", tmp_path / "epoch-001.pt"
    torch.save(previous, base)
    digest = hashlib.sha256(base.read_bytes()).hexdigest()
    monkeypatch.setattr(tuned, "BASE_SHA256", digest)
    weights = {
        "proj_encoder.weight": torch.full((4, 2), 0.25),
        "encoder.encoders.0.weight": torch.full((4,), -0.125, dtype=torch.float16),
        "encoder.after_norm.bias": torch.full((4,), 0.5, dtype=torch.bfloat16),
    }
    torch.save(dict(base_sha256=digest, weights=weights), checkpoint)
    tuned.apply_updates(video, tuned.load_updates(checkpoint, base))
    for key, value in video.state_dict().items():
        expected = weights[key].float() if key in weights else previous[key]
        assert torch.equal(expected, value)
    torch.save(dict(base_sha256="wrong", weights=weights), checkpoint)
    with pytest.raises(ValueError, match="stock model"):
        tuned.load_updates(checkpoint, base)
    torch.save(dict(base_sha256=digest, weights={}), checkpoint)
    with pytest.raises(ValueError, match="nonempty"):
        tuned.load_updates(checkpoint, base)
    base.write_bytes(b"changed")
    with pytest.raises(ValueError, match="frozen Mac decoder"):
        tuned.load_updates(checkpoint, base)


@pytest.mark.parametrize("name,bad", [
    ("encoder.encoders.0.running_mean", torch.ones(4)),
    ("encoder.encoders.99.weight", torch.ones(4)),
    ("decoder.bias", torch.ones(5)),
    ("frontend.bias", torch.ones(2)),
    ("ctc.bias", torch.ones(5)),
    ("proj_encoder.bias", torch.ones(3)),
    ("proj_encoder.bias", torch.ones(4, dtype=torch.int32)),
    ("proj_encoder.bias", torch.full((4,), float("nan"))),
    ("proj_encoder.bias", torch.full((4,), 70000.0)),
])
def test_invalid_update_is_rejected_before_mutating_model(name, bad):
    video = tiny_video()
    before = video.encoder.after_norm.bias.clone()
    with pytest.raises(ValueError):
        tuned.apply_updates(video, {"encoder.after_norm.bias": torch.ones(4), name: bad})
    assert torch.equal(video.encoder.after_norm.bias, before)


def test_study_destination_is_isolated(tmp_path):
    existing = tmp_path / "model.safetensors"
    existing.write_bytes(b"old model")
    for path in [existing, tuned.SERVER / "models/test.safetensors", tmp_path / "a.pt",
                 tmp_path / "Trial.app/Contents/Resources/MacReader.safetensors"]:
        with pytest.raises(ValueError):
            tuned.check_destination(path)
    tuned.check_destination(tmp_path / "new.safetensors")


@pytest.mark.skipif(os.getenv("LIPSYNC_EXPORT_SMOKE") != "1", reason="Optional full-size Mac export")
def test_export_sparse_replacements_with_stock_reader(tmp_path):
    import mlx.core as mx
    import numpy as np

    base = torch.load(tuned.BASE, mmap=True, weights_only=True, map_location="cpu")
    name = "encoder.encoders.10.self_attn.linear_q.weight"
    replacement = base[name].clone()
    replacement[0, 0] += 0.25
    bias = base["encoder.after_norm.bias"] + 0.01
    checkpoint, output = tmp_path / "epoch-001.pt", tmp_path / "MacReader.safetensors"
    torch.save(dict(base_sha256=tuned.BASE_SHA256, weights={
        name: replacement, "encoder.after_norm.bias": bias,
    }), checkpoint)
    tuned.export(checkpoint, output)
    reader = mx.load(str(output))
    assert len(reader) == 612 and not any(key.startswith("decoder.") for key in reader)
    for key, expected in [("norm.bias", bias), ("projection.weight", base["proj_encoder.weight"]),
                          ("ctc.bias", base["ctc.ctc_lo.bias"])]:
        np.testing.assert_array_equal(np.array(reader[key]), expected.half().numpy())
    qkv = torch.cat([replacement, base[name.replace("_q.", "_k.")], base[name.replace("_q.", "_v.")]])
    for prefix, weight in [("layers.10.qkv", qkv), ("ctc", base["ctc.ctc_lo.weight"])]:
        packed = mx.quantize(mx.array(weight.half().numpy()), group_size=64, bits=6)
        for suffix, expected in zip(("weight", "scales", "biases"), packed, strict=True):
            assert mx.array_equal(reader[f"{prefix}.{suffix}"], expected).item()
