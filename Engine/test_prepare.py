"""Preparation tests run offline. Real-weight checks require a local export."""

import hashlib
import json
import subprocess
from pathlib import Path
from types import SimpleNamespace

import pytest
from safetensors import safe_open

import prepare


def test_offline_never_fetches_or_overwrites_corrupt_files(tmp_path, monkeypatch):
    def no_network(*args, **kwargs):
        pytest.fail("Offline preparation attempted to start curl")

    monkeypatch.setattr(subprocess, "run", no_network)
    target = tmp_path / "config.json"
    args = ("test/repo", "revision", target.name, target, hashlib.sha256(b"{}").hexdigest())
    with pytest.raises(FileNotFoundError):
        prepare.acquire(*args, offline=True)
    target.write_bytes(b"bad")
    with pytest.raises(ValueError, match="SHA-256"):
        prepare.acquire(*args, offline=True)
    assert target.read_bytes() == b"bad"
    target.write_bytes(b"{}")
    prepare.acquire(*args, offline=True)


def test_partial_not_published_until_hash_matches(tmp_path, monkeypatch):
    target = tmp_path / "model.safetensors"
    args = ("test/repo", "revision", target.name, target, hashlib.sha256(b"model").hexdigest())

    def interrupted_transfer(argv, check):
        assert check and argv[-1] == "https://huggingface.co/test/repo/resolve/revision/model.safetensors"
        Path(argv[argv.index("--output") + 1]).write_bytes(b"mod")

    monkeypatch.setattr(subprocess, "run", interrupted_transfer)
    with pytest.raises(ValueError, match="SHA-256"):
        prepare.acquire(*args, offline=False)
    assert not target.exists()
    (tmp_path / "model.safetensors.part").write_bytes(b"model")
    prepare.acquire(*args, offline=False)
    assert target.read_bytes() == b"model"


def test_conversion_verifies_before_loading(tmp_path, monkeypatch):
    torch = pytest.importorskip("torch")
    path = tmp_path / "unsafe.pt"
    path.write_bytes(b"not the pinned archive")
    monkeypatch.setattr(torch, "load", lambda *a, **kw: pytest.fail("Unverified checkpoint opened"))
    for digest in (prepare.VISUAL_SHA, prepare.sha256(path)):
        with pytest.raises(ValueError, match="SHA-256"):
            prepare.load_verified(path, digest)


def test_converter_keeps_torch_layout_and_token_order(tmp_path, monkeypatch):
    torch = pytest.importorskip("torch")
    names = ["<s>", "<pad>", "</s>", "<unk>"] + [str(i) for i in range(996)]
    original = torch.arange(12, dtype=torch.float32).view(3, 4)
    raw = {
        "model": {"encoder.w2v_model.test": original, "decoder.test": original},
        "task_state": {"target_dictionary": SimpleNamespace(state={"symbols": names})},
    }
    monkeypatch.setattr(prepare, "load_verified", lambda *args: raw)
    prepare.convert(None, tmp_path, visual=True)
    assert json.loads((tmp_path / "pieces.json").read_text()) == names
    with safe_open(tmp_path / "visual.safetensors", framework="pt") as archive:
        assert set(archive.keys()) == {"test", "decoder.test"}
        for name in archive.keys():
            value = archive.get_tensor(name)
            assert value.dtype == torch.float16
            assert torch.equal(value, original.half())


def test_stage3_has_separate_projection_and_lora(tmp_path, monkeypatch):
    torch = pytest.importorskip("torch")
    tensors = {
        "llm.base_model.model.lm_head.lora_A.default.weight": torch.zeros(2, 4),
        "modality_projection.0.weight": torch.ones(3, 2),
    }
    monkeypatch.setattr(prepare, "load_verified", lambda *args: {"model": tensors})
    prepare.convert(None, tmp_path, visual=False)
    adapter = tmp_path / "adapter.safetensors"
    with safe_open(adapter, framework="pt") as archive:
        assert set(archive.keys()) == tensors.keys()
        assert archive.metadata()["source_sha256"] == prepare.STAGE3_SHA
    tensors["unrelated"] = torch.zeros(1)
    with pytest.raises(ValueError, match="Unexpected Stage 3"):
        prepare.convert(None, tmp_path, visual=False)


def test_check_only_needs_verified_runtime_files(tmp_path, monkeypatch):
    monkeypatch.setattr(prepare, "MODELS", tmp_path)
    digest = hashlib.sha256(b"verified").hexdigest()
    monkeypatch.setattr(prepare, "EXPORTS", {"visual.safetensors": digest})
    monkeypatch.setattr(prepare, "RERANKER", ("repo", "revision", {"model.safetensors": digest}))
    (tmp_path / "visual.safetensors").write_bytes(b"verified")
    folder = tmp_path / "qwen35-9b"
    folder.mkdir()
    (folder / "model.safetensors").write_bytes(b"verified")
    monkeypatch.setattr("sys.argv", ["prepare.py", "--check"])
    prepare.main()
    (folder / "unexpected.safetensors").touch()
    with pytest.raises(SystemExit, match="1"):
        prepare.main()
    (tmp_path / "visual.safetensors").write_bytes(b"modified")
    with pytest.raises(ValueError, match="Unexpected visual"):
        prepare.verify_flare()
