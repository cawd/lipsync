import hashlib
import io
from types import SimpleNamespace

import numpy as np
import pytest

pytest.importorskip("torch")
from prime import sw35_eval as sw


def test_fetch_verifies_pinned_bytes_and_rejects_modified_cache(tmp_path, monkeypatch):
    payload = b"pinned"
    specs = {"test": ("https://example.invalid/file", len(payload), hashlib.sha256(payload).hexdigest())}
    monkeypatch.setattr(sw, "FILES", specs)
    monkeypatch.setattr(sw, "urlopen", lambda *args, **kwargs: io.BytesIO(b"broken"))
    with pytest.raises(ValueError, match="Checksum mismatch"):
        sw.prepare(tmp_path, True)
    assert list(tmp_path.iterdir()) == []
    monkeypatch.setattr(sw, "urlopen", lambda *args, **kwargs: io.BytesIO(payload))
    sw.prepare(tmp_path, True)
    sw.prepare(tmp_path, False)
    (tmp_path / "test").write_bytes(b"edited")
    with pytest.raises(ValueError, match="Checksum mismatch"):
        sw.prepare(tmp_path, False)


def test_visual_only_hybrid_scoring_and_greedy_fallback():
    tokens = ["<blank>", "<unk>", "▁Hello", "▁World", "<eos>"]
    x = bytes([0]) * 7744 + bytes([255]) * 7744 * 5
    ctc = np.eye(len(tokens), dtype=np.float32)[[2, 2, 0, 2, 3, 4]]
    encoded = np.zeros((1, 6, 768), dtype=np.float32)

    def run(names, inputs):
        assert names == ["enc_feat", "log_probs"] and list(inputs) == ["video"]
        pixels = inputs["video"]
        assert pixels.dtype == np.float32 and pixels.shape == (1, 1, 6, 88, 88)
        assert pixels[0, 0, 0, 0, 0] == pytest.approx(-.421/.165)
        assert pixels[0, 0, 1, 0, 0] == pytest.approx(.579/.165)
        return encoded, ctc

    def decode(features, scores, *, beam_size):
        assert features is encoded and scores is ctc and beam_size == 4
        return [SimpleNamespace(text=f"guess {i}") for i in range(beam_size)]

    encoder = SimpleNamespace(run=run)
    decoder = SimpleNamespace(decode=decode)
    assert sw.predict(x, encoder, decoder, tokens, 4) == ["guess 0", "guess 1", "guess 2"]
    decoder.decode = lambda *args, **kwargs: []
    assert sw.predict(x, encoder, decoder, tokens, 4) == ["hello hello world"]


def test_offline_mode_never_fetches_missing_files(tmp_path, monkeypatch):
    monkeypatch.setattr(sw, "urlopen", lambda *args, **kwargs: pytest.fail("Unexpected download"))
    with pytest.raises(ValueError, match="Missing"):
        sw.prepare(tmp_path, False)
