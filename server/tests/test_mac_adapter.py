"""Exercise atomic Mac projection replacement without user data or a checkpoint."""

import hashlib

import pytest

from mac_adapter import export_projection

torch = pytest.importorskip("torch")


@pytest.fixture
def model(tmp_path, monkeypatch):
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path))
    checkpoint = tmp_path / "base.pth"
    monkeypatch.setenv("LIPSYNC_MODEL", str(checkpoint))
    base = {
        "proj_encoder.weight": torch.full((768, 512), 0.25),
        "proj_encoder.bias": torch.full((768,), 0.125),
        "encoder.after_norm.weight": torch.ones(768),
        "encoder.after_norm.bias": torch.zeros(768),
        "ctc.ctc_lo.bias": torch.full((5049,), 0.5),
    }
    torch.save(base, checkpoint)
    adapter = {
        "base_id": hashlib.sha256(base["proj_encoder.weight"].numpy().tobytes()).hexdigest(),
        "weights": {"up.weight": torch.full((768, 8), 0.125),
                    "down.weight": torch.full((8, 512), 0.5)},
    }
    folder = tmp_path / "tester"
    folder.mkdir()
    return base, adapter, folder / "adapter.pt", tmp_path / "output" / "projection.bin"


def test_projection_is_an_absolute_replacement_and_stock_is_restorable(model):
    base, adapter, path, output = model
    stock = export_projection("tester", output).read_bytes()
    assert stock[:8] == b"LSPROJ1\0"
    assert stock[8:40] == hashlib.sha256(b"".join(
        tensor.half().numpy().tobytes() for tensor in list(base.values())[1:])).digest()
    assert stock[40:72] == hashlib.sha256(stock[72:]).digest()
    assert stock[72:] == base["proj_encoder.weight"].half().numpy().tobytes()

    torch.save(adapter, path)
    personalized = export_projection("tester", output).read_bytes()
    assert personalized[:40] == stock[:40]
    assert personalized[40:72] == hashlib.sha256(personalized[72:]).digest()
    assert personalized[72:] == torch.full((768, 512), 0.75, dtype=torch.float16).numpy().tobytes()
    assert export_projection("tester", output).read_bytes() == personalized
    assert output.stat().st_mode & 0o077 == 0
    path.unlink()
    assert export_projection("tester", output).read_bytes() == stock


@pytest.mark.parametrize("bad", ["base_id", "shape", "overflow"])
def test_bad_adapter_preserves_last_published_projection(model, bad):
    _, adapter, path, output = model
    original = export_projection("tester", output).read_bytes()
    if bad == "base_id":
        adapter["base_id"] = "wrong"
    elif bad == "shape":
        adapter["weights"]["down.weight"] = torch.ones(1, 512)
    else:
        adapter["weights"]["down.weight"].fill_(1e8)
    torch.save(adapter, path)
    with pytest.raises(ValueError):
        export_projection("tester", output)
    assert output.read_bytes() == original
