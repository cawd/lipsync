"""Tiny synthetic files only. Never touch installed weights in the test suite."""
import hashlib
import json

import pytest

torch = pytest.importorskip("torch")
from prime import verify_overnight as verify


def test_digest_check_rejects_swapped_or_linked_artifacts(tmp_path):
    path = tmp_path / "packet"
    path.write_bytes(b"selected")
    digest = hashlib.sha256(b"selected").hexdigest()
    verify.check(path, digest)
    link = tmp_path / "other"
    link.symlink_to(path)
    with pytest.raises(ValueError):
        verify.check(link, digest)
    path.write_bytes(b"stale")
    with pytest.raises(ValueError):
        verify.check(path, digest)


def test_quick_rebuild_includes_header_and_unmodified_encoder(monkeypatch):
    size = 768*512*2
    header = json.dumps({"projection.weight": dict(dtype="F16", shape=[768,512],
                                                  data_offsets=[1,1+size])}).encode()
    prefix = len(header).to_bytes(8, "little")+header+b"h"
    original = prefix + b"x"*size + b"z"
    expected = hashlib.sha256(prefix+bytes(size)+b"z").hexdigest()
    monkeypatch.setattr(verify, "QUICK", expected)
    good = torch.zeros(768,512)
    verify.verify_quick(original,good)
    with pytest.raises(ValueError):
        verify.verify_quick(original[:-1]+b"w",good)
    with pytest.raises(ValueError):
        verify.verify_quick(original,good.T)
    with pytest.raises(ValueError):
        verify.verify_quick(original,good+1)
