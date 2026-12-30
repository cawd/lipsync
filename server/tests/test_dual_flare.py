"""Synthetic crop, feature-routing and scoring checks. No trained model needed."""
import hashlib
from io import BytesIO
import json
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import dual_flare as run


def cohort(root):
    rows = [dict(id="clip-a", reference="first try"), dict(id="clip-b", reference="next test"),
            dict(id="missing", reference="last example", missing=True)]
    (root / "manifest.json").write_text(json.dumps(rows))
    digest = hashlib.sha256()
    for i, row in enumerate(rows):
        for j, ext in enumerate((".gray", ".face")):
            raw = b""
            if not row.get("missing"):
                raw = bytes([50 + 2*i + j]) * (88 * 88 * (5 + i))
                (root / (row["id"] + ext)).write_bytes(raw)
            digest.update(hashlib.sha256(raw).digest())
        digest.update(hashlib.sha256(row["reference"].encode()).digest())
    return digest.hexdigest()


def test_cohort_digest_counts_and_inventory(tmp_path):
    digest = cohort(tmp_path)
    pairs = run.read_cohort(tmp_path, digest, 3, 6)
    assert [len(p.mouth) // 7744 for p in pairs] == [5, 6, 0]
    assert not pairs[-1].mouth and not pairs[-1].face
    for args in ((digest, 2, 6), (digest, 3, 5), ("0"*64, 3, 6)):
        with pytest.raises(ValueError):
            run.read_cohort(tmp_path, *args)
    (tmp_path / "extra.face").write_bytes(b"x")
    with pytest.raises(ValueError, match="inventory"):
        run.read_cohort(tmp_path, digest, 3, 6)


@pytest.mark.parametrize("change", ("face", "gray", "labels", "reorder", "link", "copy", "mismatch", "missing"))
def test_bad_pair_fails_before_scoring(tmp_path, change):
    digest = cohort(tmp_path)
    face = tmp_path / "clip-a.face"
    if change in ("gray", "face"):
        (tmp_path / ("clip-a." + change)).write_bytes(b"x" * 7744 * 5)
    elif change in ("labels", "reorder"):
        manifest = tmp_path / "manifest.json"
        rows = json.loads(manifest.read_text())
        if change == "labels":
            rows[1]["reference"] = "new reference"
        else:
            rows.reverse()
        manifest.write_text(json.dumps(rows))
    elif change == "link":
        face.rename(tmp_path / "backing")
        face.symlink_to(tmp_path / "backing")
    elif change == "copy":
        face.write_bytes((tmp_path / "clip-a.gray").read_bytes())
    elif change == "mismatch":
        face.write_bytes(b"x" * 7744 * 6)
    else:
        (tmp_path / "missing.gray").write_bytes(b"")
    with pytest.raises(ValueError):
        run.read_cohort(tmp_path, digest, 3, 6)


def test_arms_use_identical_mouth_beam_and_no_metadata(tmp_path, capsys):
    pairs = run.read_cohort(tmp_path, cohort(tmp_path), 3, 6)
    calls = []

    def predict(mouth, *, beam, face):
        assert type(mouth) is bytes and beam == 6
        calls.append((mouth, face))
        if mouth == pairs[0].mouth:
            return ["first try"] if face else ["bad guess", "first try"]
        return ["next miss"] if face else ["next test"]

    result = run.score(pairs, predict, lambda: None)
    a, b, _ = pairs
    assert calls == [(a.mouth, None), (a.mouth, a.face), (b.mouth, b.face), (b.mouth, None)]
    assert data(result["lips"]) == (3, 6, 4, 2, 1, 1, 2)
    assert data(result["both"]) == (3, 6, 3, 3, 1, 1, 2)
    assert result["both"]["wer"] == .5
    assert result["paired"] == dict(improved=1, hurt=1, tied=1, gained_exact=1, lost_exact=1,
                                     delta_errors=-1, delta_wer_pp=-100/6, delta_exact=0, delta_exact_pp=0)
    output = capsys.readouterr().out + json.dumps(result)
    assert all(s not in output for s in ("first try", "clip-a", "bad guess", "next miss"))


def data(row):
    return tuple(row[k] for k in ("clips", "words", "errors", "best3", "exact", "empty", "timed"))


def test_feature_order_and_masking_preserve_original_mouth_path():
    rows = []

    def frontend(x, *, face=False):
        rows.append((x, face))
        return torch.full((len(x), 2), 8. if face else 5.)

    fake = SimpleNamespace(frontend=frontend)
    mouth = torch.zeros(5, 88, 88, dtype=torch.uint8)
    face = torch.full_like(mouth, 255)
    control = run.Flare.visual_streams(fake, mouth)
    assert len(rows) == 1
    assert torch.equal(control, torch.nn.functional.pad(torch.full((5, 2), 5.), (4, 0)))
    both = run.Flare.visual_streams(fake, mouth, face=face)
    assert both[0].tolist() == [0., 0., 8., 8., 5., 5.]
    assert [flag for x, flag in rows] == [False, False, True]
    assert torch.equal(rows[0][0], rows[1][0])
    assert rows[0][0][0, 0, 0].item() == pytest.approx(-.421/.165)
    assert rows[2][0][0, 0, 0].item() == pytest.approx((1-.421)/.165)
    with pytest.raises(ValueError, match="synchronized"):
        run.Flare.visual_streams(fake, mouth, face=face[:-1])


def test_shared_backbone_and_separate_projections():
    weights = {f"feature_extractor_video_{name}.resnet.{i}": torch.tensor([i])
               for name in ("lip", "face") for i in range(89)}
    weights.update({"post_extract_proj.weight": torch.empty(768, 2304, device="meta"),
                    "decoder.embed_tokens.weight": torch.empty(1000, 768, device="meta"),
                    "feature_extractor_video_lip.proj.weight": torch.tensor([5]),
                    "feature_extractor_video_face.proj.weight": torch.tensor([6])})
    run.check_branches(weights)
    with pytest.raises(ValueError, match="backbone"):
        run.check_branches(weights | {"feature_extractor_video_face.resnet.0": torch.tensor([1])})
    with pytest.raises(ValueError, match="projections"):
        run.check_branches(weights | {"feature_extractor_video_face.proj.weight": torch.tensor([5])})


def test_corrupt_fetch_never_publishes_a_checkpoint(tmp_path, monkeypatch):
    path = tmp_path / "large.pt"
    monkeypatch.setattr(run, "LARGE_BYTES", 3)
    monkeypatch.setattr(run, "CHECKSUM", hashlib.sha256(b"abc").hexdigest())
    monkeypatch.setattr(run, "urlopen", lambda *a, **kw: BytesIO(b"bad"))
    with pytest.raises(ValueError, match="invalid"):
        run.checkpoint(path, True)
    assert not path.exists()
    monkeypatch.setattr(run, "urlopen", lambda *a, **kw: BytesIO(b"abc"))
    assert run.checkpoint(path, True).read_bytes() == b"abc"
