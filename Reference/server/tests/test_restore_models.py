"""Synthetic archives only. No network, model downloads, or user profile."""
from hashlib import sha256
from importlib.util import spec_from_file_location, module_from_spec
import json
from pathlib import Path
import zipfile

import pytest

ROOT = Path(__file__).resolve().parents[2]
spec = spec_from_file_location("restore", ROOT / "scripts/restore_models.py")
restore = module_from_spec(spec)
spec.loader.exec_module(restore)
PATH = "server/models/mock.safetensors"
PAYLOAD = b"this is a test model"


def sample(tmp_path, key=PATH, extra=None):
    archive = tmp_path / "mock.zip"
    with zipfile.ZipFile(archive, "w") as z:
        z.writestr(key, PAYLOAD)
        if extra is not None:
            z.writestr(extra, b"not in manifest")
    info = dict(path=key, size=len(PAYLOAD), sha256=sha256(PAYLOAD).hexdigest())
    package = dict(archive=archive.name, files=[info], size=archive.stat().st_size,
                   sha256=sha256(archive.read_bytes()).hexdigest())
    return dict(version=1, repository=restore.REPOSITORY, tag="snapshot-2026-12-30", packages={"mock":package})


def validate(tmp_path, value):
    manifest = tmp_path / "manifest.json"
    manifest.write_text(json.dumps(value))
    return restore.read_manifest(manifest)


def test_manifest_and_pinned_readers():
    data = restore.read_manifest(ROOT / "models/manifest.json")
    packages = data["packages"]
    assert set(restore.selection(packages, ["mac", "iphone"])) == {"shared", "mac", "iphone"}
    assert restore.selection(packages, ["personal"]) == ["personal"]
    assert restore.selection(packages, ["all"])[-1] == "mac"
    hashes = (ROOT / "models/SHA256SUMS").read_text().splitlines()
    check = {line.split()[1]: line.split()[0] for line in hashes}
    assert check.pop("manifest.json") == sha256((ROOT / "models/manifest.json").read_bytes()).hexdigest()
    assert check == {p["archive"]:p["sha256"] for p in packages.values()}
    source = (ROOT / "LipSyncMac/ResearchReader.swift").read_text()
    weights = [i for i in packages["personal"]["files"] if i["path"].endswith(".safetensors")]
    assert len(weights) == 2 and all(i["sha256"] in source for i in weights)


def test_extract_once_then_works_offline(tmp_path):
    data = validate(tmp_path, sample(tmp_path))
    output = tmp_path / "output"
    restore.restore(data, ["mock"], output, archives=tmp_path)
    path = output / PATH
    assert path.read_bytes() == PAYLOAD
    before = path.stat().st_ino
    (tmp_path/"mock.zip").unlink()
    restore.restore(data, ["mock"], output)
    restore.restore(data, ["mock"], output, check=True)
    assert before == path.stat().st_ino
    path.write_bytes(b"A" * len(PAYLOAD))
    with pytest.raises(ValueError, match="Checksum"):
        restore.restore(data, ["mock"], output)
    assert path.read_bytes() == b"A" * len(PAYLOAD)


@pytest.mark.parametrize("key", ["server/models/../../over", "/tmp/target", ".git/config",
                                 "model-recovery/.git/config", "server/models/a\\..\\b",
                                 "server/models/./x", "server/data/server-token"])
def test_reject_unsafe_destination(tmp_path, key):
    with pytest.raises(ValueError):
        validate(tmp_path, sample(tmp_path, key))


@pytest.mark.parametrize("bad", ["archive", "item", "extra", "parent", "link"])
def test_corrupt_or_unsafe_artifacts_never_install(tmp_path, bad):
    root = tmp_path / "stage"
    outside = tmp_path / "outside"
    outside.mkdir()
    data = sample(tmp_path, extra="../over" if bad == "extra" else None)
    if bad == "archive":
        (tmp_path/"mock.zip").write_bytes(b"X")
    if bad == "item":
        data["packages"]["mock"]["files"][0]["sha256"] = "0"*64
    if bad == "parent":
        root.mkdir()
        (root/"server").symlink_to(outside, target_is_directory=True)
    if bad == "link":
        (root/PATH).parent.mkdir(parents=True)
        (root/PATH).symlink_to(outside/"another")
    with pytest.raises(ValueError):
        restore.restore(data, ["mock"], root, archives=tmp_path)
    assert not (root/PATH).exists() and not list(outside.iterdir())
    assert not list(root.glob(".lipsync-restore-*"))


def test_missing_check_is_read_only(tmp_path):
    dst = tmp_path / "absent"
    with pytest.raises(ValueError):
        restore.restore(sample(tmp_path), ["mock"], dst, check=True)
    assert not dst.exists()
