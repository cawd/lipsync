from hashlib import sha256
import io
import json
import sys
from types import SimpleNamespace

import numpy as np
import pytest

from prime import heard_eval as heard
from train import word_errors


TOKENS = ["<blank>", "▁HEL", "LO", "▁WORLD", "<eos>"]


class FakeCTC:
    def __init__(self, path):
        self.path = path
        self.videos = []

    def run(self, outputs, inputs):
        assert outputs == ["log_probs"] and list(inputs) == ["video"]
        self.videos.append(inputs["video"].copy())
        return [np.eye(len(TOKENS), dtype=np.float32)[self.path]]


def test_input_normalization_and_ctc_order():
    raw = bytes([0, 255])*88*44*7
    video = heard.normalize(raw)
    assert video.shape == (1, 1, 7, 88, 88) and video.dtype == np.float32
    np.testing.assert_allclose(video[0, 0, 0, 0, :2], [-.421/.165, .579/.165], rtol=1e-6)
    assert heard.decode(FakeCTC([1, 1, 2, 0, 2, 4, 3]), video, TOKENS) == "HELLOLO WORLD"
    assert heard.decode(FakeCTC([0, 4, 4, 0, 0, 4, 0]), video, TOKENS) == ""
    with pytest.raises(ValueError, match="CTC"):
        heard.decode(FakeCTC([1]), video, TOKENS)


@pytest.mark.parametrize("size", [0, 4*7744, 5*7744+1, 501*7744])
def test_frame_limits(size):
    with pytest.raises(ValueError):
        heard.normalize(bytes(size))


def test_blind_pair_with_tracking_failure(tmp_path):
    manifest = tmp_path / "manifest.json"
    rows = [{"id": "clip1", "reference": "Hello, world!"}, {"id": "clip2", "reference": "Missed"}]
    manifest.write_text(json.dumps(rows))
    (tmp_path / "clip1.gray").write_bytes(bytes(7744*5))
    engines = {"stock": FakeCTC([1, 1, 2, 0, 0]), "tuned": FakeCTC([1, 2, 3, 3, 4])}
    with pytest.raises(ValueError, match="Missing"):
        list(heard.examples(tmp_path, None, False))
    result = heard.compare(engines, TOKENS, manifest, allow_missing=True, predictions=True)
    assert (result["clips"], result["words"], result["missing"]) == (2, 3, 1)
    assert result["models"]["stock"]["word_errors"] == 2
    assert result["models"]["tuned"]["word_errors"] == 1
    assert result["models"]["tuned"]["exact"] == 1
    assert result["gain_pp"] == pytest.approx(100/3)
    assert result["improved"] == 1 and result["hurt"] == 0
    assert result["predictions"][-1] == dict(id="clip2", stock="", tuned="")
    np.testing.assert_array_equal(engines["stock"].videos, engines["tuned"].videos)
    assert len(engines["stock"].videos) == 1
    rows[0]["reference"] = "changed"
    manifest.write_text(json.dumps(rows))
    changed = heard.compare(engines, TOKENS, tmp_path, allow_missing=True)
    assert "predictions" not in changed and changed["dataset_sha256"] != result["dataset_sha256"]
    assert len(list(heard.examples(tmp_path, 1, False))) == 1


def test_no_duplicate_or_linked_crops(tmp_path):
    manifest = tmp_path / "valid.json"
    for key in ("a", "b"):
        (tmp_path / (key+".gray")).write_bytes(bytes(7744*6))
    for keys in (["a", "a"], ["a", "b"], ["../outside"]):
        manifest.write_text(json.dumps([dict(id=k, reference="x") for k in keys]))
        with pytest.raises(ValueError):
            list(heard.examples(manifest, None, True))
    manifest.write_text('[{"id":"link","reference":"x"}]')
    (tmp_path / "link.gray").symlink_to(tmp_path / "a.gray")
    with pytest.raises(ValueError, match="Linked"):
        list(heard.examples(manifest, None, True))


def test_download_is_opt_in_and_hash_checked_before_publication(tmp_path, monkeypatch):
    data = json.dumps(TOKENS).encode()
    monkeypatch.setattr(heard, "VOCAB", len(TOKENS))
    monkeypatch.setattr(heard, "FILES", {"tokens.json": ("rev", "tokens.json", len(data), sha256(data).hexdigest())})
    monkeypatch.setattr(heard, "urlopen", lambda *a, **k: io.BytesIO(bytes(len(data))))
    with pytest.raises(FileNotFoundError):
        heard.release(tmp_path, False)
    with pytest.raises(ValueError, match="SHA-256"):
        heard.release(tmp_path, True)
    assert list(tmp_path.iterdir()) == []
    monkeypatch.setattr(heard, "urlopen", lambda *a, **k: io.BytesIO(data))
    assert heard.release(tmp_path, True) == TOKENS
    assert heard.release(tmp_path, False) == TOKENS
    (tmp_path / "tokens.json").write_bytes(b"changed")
    with pytest.raises(ValueError, match="SHA-256"):
        heard.release(tmp_path, True)


def test_provider_cannot_silently_fall_back(monkeypatch):
    options = SimpleNamespace(add_session_config_entry=lambda *a: None)
    ort = SimpleNamespace(SessionOptions=lambda: options, get_available_providers=lambda: ["CPUExecutionProvider"])
    monkeypatch.setitem(sys.modules, "onnxruntime", ort)
    with pytest.raises(RuntimeError, match="CUDA requested"):
        heard.session("mock", "cuda", 1)
    ort.get_available_providers = lambda: ["CUDAExecutionProvider", "CPUExecutionProvider"]
    ort.InferenceSession = lambda *args, **kwargs: SimpleNamespace(get_providers=lambda: ["CPUExecutionProvider"])
    with pytest.raises(RuntimeError, match="initialize"):
        heard.session("mock", "cuda", 1)


@pytest.mark.parametrize("hyp", ["", "I'M going home.", "I was going out", "I could stop here!"])
def test_matches_project_word_errors(hyp):
    text = "I'm going home"
    assert heard.edits(text, hyp) == word_errors(text, hyp)
