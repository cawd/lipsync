"""Blind SSR7000 stock predictor tests. No checkpoint, models, GPU or real clips."""
from hashlib import sha256
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")

from prime import ssr_decode as worker


def blind_rows(monkeypatch, tmp_path):
    # Deliberately out of duration order, a failed track and a final short batch.
    rows = []
    for i, n in enumerate((11, 0, 8, 15, 9, 17, 14, 10)):
        key = f"ssr_{i:03}"
        raw = bytes([i]) * worker.proxy.FRAME * n
        if n:
            (tmp_path / (key+".gray")).write_bytes(raw)
        rows.append(dict(id=key, frames=n, path=key+".gray", sha256=sha256(raw).hexdigest() if n else None))
    monkeypatch.setattr(worker.proxy, "IDS", tuple(row["id"] for row in rows))
    raw = worker.proxy.encode(rows)
    (tmp_path / "index.json").write_bytes(raw)
    (tmp_path / "SOURCE.txt").write_bytes(worker.proxy.SOURCE)
    return rows, sha256(raw).hexdigest()


def test_proxy_index_and_all_crops_checked_before_any_weights(monkeypatch, tmp_path):
    root = tmp_path.resolve()
    rows, pin = blind_rows(monkeypatch, root)
    monkeypatch.setattr(worker, "stock", lambda: pytest.fail("stock loaded before verification"))
    monkeypatch.setattr(worker.torch.cuda, "is_available", lambda: pytest.fail("too early for CUDA"))
    with pytest.raises(ValueError, match="changed"):
        worker.predict(root, "0"*64)
    (root / "transcript.json").write_text("{}")
    with pytest.raises(ValueError, match="unexpected"):
        worker.predict(root, pin)
    (root / "transcript.json").unlink()
    (root / rows[-1]["path"]).write_bytes(b"wrong")
    with pytest.raises(ValueError, match="changed"):
        worker.predict(root, pin)


def test_proxy_uses_unpadded_sorted_batches_and_only_top_hypothesis(monkeypatch, tmp_path):
    rows, _ = blind_rows(monkeypatch, tmp_path)
    calls = []
    reader = SimpleNamespace(video=object())

    def frontend(video, records, device):
        assert video is reader.video and device == "cuda"
        assert torch.is_inference_mode_enabled()
        out = torch.zeros((len(records), max(r[0] for r in records), 2))
        for i, (n, path, digest, target) in enumerate(records):
            assert target is None and path.parent == tmp_path
            assert digest == sha256(path.read_bytes()).digest()
            out[i, :n] = n
        return out

    def predict(model, batches, width):
        assert model is reader and width == 6
        [(inputs, references)] = batches
        assert references == []
        lengths = []
        for x, goal in inputs:
            assert goal is None and torch.all(x == len(x)).item()
            lengths.append(len(x))
        calls.append(lengths)
        return [[f"frames {n}", "ignore this", "also ignore"] for n in lengths]

    monkeypatch.setattr(worker.fusion.ft, "frontend", frontend)
    monkeypatch.setattr(worker.fusion.beam, "predict", predict)
    actual = worker.decode(tmp_path, rows, reader)
    assert calls == [[8, 9, 10, 11, 14, 15], [17]]
    assert actual == [dict(id=r["id"], hypothesis=f'frames {r["frames"]}' if r["frames"] else "") for r in rows]
    rows[0]["reference"] = "do not read this"
    with pytest.raises(ValueError, match="schema"):
        worker.decode(tmp_path, rows, reader)


@pytest.mark.parametrize("dtype,number", [(torch.float16, 1.), (torch.float32, float("nan"))])
def test_proxy_rejects_reduced_or_invalid_features(monkeypatch, tmp_path, dtype, number):
    rows, _ = blind_rows(monkeypatch, tmp_path)
    monkeypatch.setattr(worker.fusion.ft, "frontend", lambda *args: torch.full((6, 15, 2), number, dtype=dtype))
    monkeypatch.setattr(worker.fusion.beam, "predict", lambda *args: pytest.fail("unsafe feature batch"))
    with pytest.raises(ValueError, match="precision"):
        worker.decode(tmp_path, rows, SimpleNamespace(video=None))


def test_proxy_stock_file_check_needs_no_prior_or_lm(monkeypatch, tmp_path):
    root = tmp_path.resolve()
    monkeypatch.chdir(root)
    monkeypatch.setattr(worker.fusion.ft, "SERVER", root)
    vendor = root / "vendor/auto_avsr"
    espnet = vendor / "espnet"
    espnet.mkdir(parents=True)
    spm = vendor / "spm/unigram"
    spm.mkdir(parents=True)
    (espnet / "sample.py").write_bytes(b"stub")
    digest = sha256(b"sample.py\0" + sha256(b"stub").digest()).hexdigest()
    monkeypatch.setattr(worker.fusion, "ESPNET", digest)
    for path, obj, key in [(root/"base.pth", worker.fusion.paired, "BASE"),
                           (spm/"unigram5000_units.txt", worker.fusion.public, "UNITS"),
                           (spm/"unigram5000.model", worker.fusion.public, "TOKENIZER")]:
        path.write_bytes(key.encode())
        monkeypatch.setattr(obj, key, sha256(path.read_bytes()).hexdigest())
    vendor_check, units, base = worker.stock_files()
    assert vendor_check == vendor and units.is_file() and base.name == "base.pth"
    base.write_bytes(b"different")
    with pytest.raises(ValueError, match="base"):
        worker.stock_files()
    (espnet / "sample.py").write_bytes(b"unexpected")
    with pytest.raises(ValueError, match="vendor"):
        worker.stock_files()
