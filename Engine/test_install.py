"""First-run setup tests. The real conversion needs the local archive."""

from argparse import Namespace
import io
import json
import os
import pickle
from collections import OrderedDict
from types import SimpleNamespace

import pytest

import install
import manifest
import prepare


def test_manifest_matches_pins():
    assert manifest.MANIFEST.read_text() == manifest.render(), "Rerun Engine/manifest.py"
    data = json.loads(manifest.MANIFEST.read_text())
    for entry in [data["flare"]["source"], *data["files"]]:
        assert entry["url"].startswith(f"https://huggingface.co/{entry['repo']}/resolve/{entry['revision']}/")
        assert len(entry["revision"]) == 40 and entry["size"] > 0


def test_conversion_verifies_before_reading(tmp_path):
    source = tmp_path / "unsafe.pt"
    source.write_bytes(b"not the pinned archive")
    with pytest.raises(ValueError, match="SHA-256"):
        install.convert(source, tmp_path)


def test_unpickler_refuses_other_globals():
    with pytest.raises(pickle.UnpicklingError):
        install._Unpickler(io.BytesIO(pickle.dumps(os.getcwd))).load()


def test_export_is_identical_to_prepare(tmp_path, monkeypatch):
    torch = pytest.importorskip("torch")
    names = ["<s>", "<pad>", "</s>", "<unk>"] + [f"▁{i}" for i in range(996)]
    generator = torch.Generator().manual_seed(0)
    base = torch.randn(6, 5, generator=generator) * 100
    model = OrderedDict({
        "encoder.w2v_model.b": base,
        "decoder.a": base.t(),
        "decoder.slice": base[2:4, 1:],
        "scalar": torch.tensor(1.5),
        "wide": torch.tensor([1e6, -1e6, 1e-9, 3.3], dtype=torch.float64),
        "Zed": torch.zeros(0, 3),
    })
    monkeypatch.setitem(install.GLOBALS, ("argparse", "Namespace"), install._Metadata)
    archive = tmp_path / "model.pt"
    dictionary = Namespace(symbols=names)
    torch.save({"model": model, "task_state": {"target_dictionary": dictionary}}, archive)
    digest = prepare.sha256(archive)

    ours, theirs = tmp_path / "ours", tmp_path / "theirs"
    ours.mkdir()
    theirs.mkdir()
    install.convert(archive, ours, expected=digest)
    raw = {"model": model, "task_state": {"target_dictionary": SimpleNamespace(state={"symbols": names})}}
    monkeypatch.setattr(prepare, "load_verified", lambda *args: raw)
    monkeypatch.setattr(prepare, "VISUAL_SHA", digest)
    prepare.convert(archive, theirs, visual=True)
    for name in ("visual.safetensors", "pieces.json"):
        assert (ours / name).read_bytes() == (theirs / name).read_bytes()


def test_real_export_matches_pins(tmp_path):
    source = prepare.MODELS / "large-finetuned.pt"
    if not source.is_file():
        pytest.skip("FLARE archive not installed")
    install.convert(source, tmp_path)
    for name in ("visual.safetensors", "pieces.json"):
        assert prepare.sha256(tmp_path / name) == prepare.EXPORTS[name]
