import json

import pytest

torch = pytest.importorskip("torch")
from prime.usr2_eval import read_inputs, score, visual_input


def dataset(root):
    frames = [bytes([n]) * (88 * 88 * 6) for n in (35, 42, 99)]
    references = ["first label", "next label", "last sample"]
    rows = []
    for idx, (data, ref) in enumerate(zip(frames, references, strict=True)):
        (root / f"{idx}.gray").write_bytes(data)
        rows.append(dict(id=str(idx), reference=ref))
    (root / "manifest.json").write_text(json.dumps(rows))
    return frames


def test_aggregate_reader_does_not_emit_text(tmp_path):
    frames = dataset(tmp_path)
    clips, digest = read_inputs(tmp_path, 2)
    assert len(clips) == 2 and digest == read_inputs(tmp_path, 2)[1]
    outputs = {frames[0]: ["first wrong", "first label"], frames[1]: []}
    results = list(score(clips, outputs.__getitem__))
    assert results[0]["event"] == "progress"
    last = results[1]
    assert last["event"] == "done" and last["clips"] == 2
    assert (last["errors"], last["words"], last["best3"], last["empty"]) == (3, 4, 2, 1)
    assert last["wer"] == .75 and last["exact"] == 0
    assert all(word not in json.dumps(results) for word in ("label", "wrong", "first"))
    with pytest.raises(ValueError):
        read_inputs(tmp_path, 4)


def test_reject_changed_duplicate_and_placeholder(tmp_path):
    clips_data = dataset(tmp_path)
    clips, _ = read_inputs(tmp_path, None)
    (tmp_path / "0.gray").write_bytes(clips_data[1])
    with pytest.raises(ValueError, match="changed"):
        list(score(clips, lambda raw: []))
    with pytest.raises(ValueError, match="Duplicate"):
        read_inputs(tmp_path, None)
    (tmp_path / "manifest.json").write_text('[{"id":"0","reference":"_"}]')
    with pytest.raises(ValueError):
        read_inputs(tmp_path, None)


def test_grayscale_layout_normalization():
    x = visual_input(bytes(88*88) + bytes([255]) * (88*88), "cpu")
    assert tuple(x.shape) == (1, 2, 88, 88)
    assert x[0, 0, 0, 0].item() == pytest.approx(-.421 / .165)
    assert x[0, 1, -1, -1].item() == pytest.approx((1-.421) / .165)
