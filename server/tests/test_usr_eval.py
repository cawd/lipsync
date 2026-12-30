"""Offline USR checks. No checkpoint, internet, public recordings or GPU needed."""
from email.message import Message
import hashlib
from io import BytesIO
import json
import math

import pytest

torch = pytest.importorskip("torch")
from prime import usr_beam, usr_eval, usr_model


def test_huge_visual_schema_from_official_zip_header():
    # SHA-256 of the sorted visual (name, shape) list parsed from the first
    # MiB of HUGE's uncompressed data.pkl with pickletools.genops, no unpickle.
    with torch.device("meta"):
        state = usr_model.Visual().state_dict()
    schema = sorted((k, list(v.shape)) for k, v in state.items())
    assert hashlib.sha256(json.dumps(schema).encode()).hexdigest() == (
        "5390576a69e3a0c445a13104a5a380ee69a699e81edd82e97c0e16ea4b51eacd")
    assert len(state) == 1037
    assert sum(v.nbytes for v in state.values()) == 3737214568
    assert all(v.dtype == (torch.int64 if k.endswith("tracked") else torch.float32)
               for k, v in state.items())


def test_strict_visual_load_rejects_duplicates_unexpected_keys_and_wrong_types(tmp_path, monkeypatch):
    monkeypatch.setattr(usr_model, "Visual", lambda: torch.nn.Linear(3, 2))
    src = tmp_path / "fake.pt"
    state = {"_orig_mod.model.backbone.weight": torch.ones(2, 3),
             "model.backbone.bias": torch.zeros(2),
             "model.backbone.encoder.frontend_a.weight": torch.zeros(1),
             "model.backbone.decoder.out_layer_av.weight": torch.zeros(1),
             "model.target_backbone.weight": torch.zeros(2, 3)}
    torch.save(state, src)
    model = usr_model.load_verified(src, "cpu")
    assert not model.training and not model.weight.requires_grad
    assert model(torch.ones(3)).tolist() == [3., 3.]
    with pytest.raises(ValueError, match="Duplicate"):
        usr_model.visual_state(state | {"model.backbone.weight": torch.zeros(2, 3)})
    for patch in ({"model.backbone.extra": torch.ones(1)}, {"model.backbone.bias": torch.ones(2).half()}):
        torch.save(state | patch, src)
        with pytest.raises(ValueError, match="unexpected|Unexpected"):
            usr_model.load_verified(src, "cpu")
    torch.save(state | {"model.backbone.bias": torch.ones(3)}, src)
    with pytest.raises(RuntimeError, match="size mismatch"):
        usr_model.load_verified(src, "cpu")


def fill(model):
    """Reproducible parameters independent of module construction order."""
    for key, value in model.named_parameters():
        x = torch.arange(value.numel()).reshape_as(value)
        x = torch.sin(x * .49 + sum(map(ord, key)) * .13)
        value.copy_(x * .4 + int("norm" in key and key.endswith("weight")))


@torch.inference_mode()
def test_reference_encoder_ctc_decoder_and_both_beams():
    # Reference values from the pinned USR 2.0 EncoderLayer, Decoder and CTC
    # at dim=8, heads=2, FFN=32, one block, 12 tokens, eval(), fill() above.
    # The joint oracle is the release's BatchBeamSearch with modality="v".
    # The matched oracle feeds its forward_one_step to attention_eval.read.
    encoder = usr_model.EncoderLayer(8, 2)
    decoder = usr_model.Decoder(8, 2, 1, 12)
    head = torch.nn.Linear(8, 12)
    for module in (encoder, decoder, head):
        fill(module)
    decoder.out_layer_v.bias[-1] = 1.7
    x = torch.cos(torch.arange(64).reshape(1, 8, 8) * .36) * math.sqrt(8)
    memory = encoder(x, usr_model.sinusoids(torch.arange(7, -8, -1), 8)[None])
    assert memory[0, 3].tolist() == pytest.approx(
        [-1.940704, -2.578698, -3.142785, -2.668750, -2.241529, -1.290776, -.648822, .591756], abs=2e-5)
    ctc = head(memory[0]).log_softmax(-1)
    assert ctc[2].tolist() == pytest.approx(
        [-6.832588, -1.701558, -9.668303, -3.632800, -4.139821, -9.060803,
         -.974552, -6.953030, -6.010134, -1.080766, -9.040643, -2.923392], abs=2e-5)
    step = decoder.bind(memory)
    cache = None
    for ids in ([11], [11, 3], [11, 3, 3]):
        logp, cache = step(torch.tensor([ids]), cache)
    assert logp[0].tolist() == pytest.approx(
        [-4.159434, -1.297246, -5.014695, -2.909531, -2.725443, -5.711136,
         -2.199164, -4.577126, -4.786422, -1.895735, -5.340430, -1.215340], abs=2e-5)
    joint = usr_beam.joint(step, memory, ctc)
    assert [path for score, path in joint] == [[1, 1, 1, 11], [6, 1, 1, 11], [1, 1, 1, 1, 11]]
    assert [score for score, _ in joint] == pytest.approx([-7.571970, -7.749744, -8.710628], abs=2e-5)
    matched = usr_beam.matched(step, memory, ctc)
    assert [[k for k in path if k != 11] for score, path in matched[:3]] == [[1], [9], [6]]
    assert [score for score, _ in matched[:3]] == pytest.approx([-5.753515, -6.130418, -6.358337], abs=2e-5)


def test_verified_asset_resume_rejects_corruption_and_links(tmp_path, monkeypatch):
    target = tmp_path / "asset"
    spec = ("https://example.invalid/fixture", 6, hashlib.sha256(b"abcdef").hexdigest())
    calls = []

    def get(request, timeout):
        calls.append(request.get_header("Range"))
        response = BytesIO(b"abc" if len(calls) == 1 else b"def")
        response.status = 200 if len(calls) == 1 else 206
        response.headers = Message()
        response.headers["Content-Range"] = "bytes 3-5/6"
        return response

    monkeypatch.setattr(usr_eval, "urlopen", get)
    assert usr_eval.obtain(target, spec, True).read_bytes() == b"abcdef"
    assert usr_eval.obtain(target, spec, True).read_bytes() == b"abcdef"
    assert calls == [None, "bytes=3-5"]
    target.write_bytes(b"nope!!")
    with pytest.raises(ValueError, match="Checksum"):
        usr_eval.obtain(target, spec, True)
    link = tmp_path / "linked"
    link.symlink_to(target)
    with pytest.raises(ValueError, match="Linked"):
        usr_eval.obtain(link, spec, True)
    calls.clear()
    out = tmp_path / "bad"
    with pytest.raises(ValueError, match="checksum"):
        usr_eval.obtain(out, (*spec[:2], "bad"), True)
    assert not out.exists()


def test_scoring_only_passes_pixels_and_reports_aggregate(tmp_path, capsys):
    pixels = b"pixels"
    src = tmp_path / "private-example.gray"
    src.write_bytes(pixels)
    clips = [(src, hashlib.sha256(pixels).digest(), "one two")]

    def decode(raw):
        assert raw == pixels
        return {"matched": ["one three", "one two"], "joint": [""]}

    result = usr_eval.score(clips, decode)
    assert result["matched"] == dict(clips=1, words=2, errors=1, exact=0, wer=.5, best3=0, empty=0)
    assert result["joint"] == dict(clips=1, words=2, errors=2, exact=0, wer=1., best3=2, empty=1)
    log = capsys.readouterr().out + json.dumps(result)
    assert all(key not in log for key in ("private-example", "one two", "one three", "pixels"))
    src.write_bytes(b"changed")
    with pytest.raises(ValueError, match="changed"):
        usr_eval.score(clips, decode)


@pytest.mark.parametrize("split,n,count,before,exact", [("dev", 97, 761, 435, 5), ("test", 101, 812, 560, 0)])
def test_prior_comparison_requires_full_denominators(split, n, count, before, exact):
    result = dict(clips=n, words=count, errors=before - 3, exact=exact + 1)
    comparison = usr_eval.comparison(split, result)
    assert comparison["delta_errors"] == -3 and comparison["delta_exact"] == 1
    assert comparison["delta_wer_pp"] == pytest.approx(-300 / count)
    with pytest.raises(ValueError, match="denominators"):
        usr_eval.comparison(split, result | {"clips": n - 1})
