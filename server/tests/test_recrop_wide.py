import json
from pathlib import Path
import sys

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from scripts import recrop_wide as crop


def pair(z):
    return [float(z.real), float(z.imag)]


def fixture(*, full=False, limited=False):
    samples = []
    wide = np.random.default_rng(5).integers(0, 256, size=(15, 128, 128), dtype=np.uint8)
    for i in range(15):
        # Preserve whole-face motion, non-unit scale and rotation.
        z = 1.25 + .2j
        points = (crop.REFERENCE - 100j)*z + (10+i) + (60-i)*1j
        eyes = points[:4].reshape(2, 2).mean(axis=1)
        marks = dict(center=pair(points[4:].mean()), dx=z.real, dy=z.imag, nose=pair(points.mean()),
                     leftEye=pair(eyes[0]), rightEye=pair(eyes[1]), lips=list(map(pair, points[4:])))
        if full:
            marks.update(eyeCorners=list(map(pair,points[:4])), faceMean=pair(points.mean()))
        samples.append(dict(seconds=(i + int(i >= 7))*.04, landmarks=marks))
    native = crop.levels(wide[:,20:108,20:108], limited)
    return dict(observations=samples, limitedRange=limited), wide, np.insert(native, 7, native[6], axis=0)


@pytest.mark.parametrize("full", [False, True])
@pytest.mark.parametrize("limited", [False, True])
def test_static_alignment_preserves_exact_motion_and_duplicate_slots(full, limited):
    meta, wide, native = fixture(full=full, limited=limited)
    result, score = crop.recrop(meta, wide, native)
    assert score["mode"] == ("six-corner" if full else "eye-center-proxy")
    assert score["frames"] == 16 and score["observations"] == 15
    assert np.array_equal(result, native)


def test_centered_window_smooths_only_the_relative_jitter():
    meta, _, _ = fixture()
    marks = [s["landmarks"] for s in meta["observations"]]
    _, center, scale = crop.transforms(marks)
    for p in marks[7]["lips"]:
        p[0] += 13
    _, after, _ = crop.transforms(marks)
    assert after[7] - center[7] == pytest.approx(1)
    assert after[0] == center[0] and after[-1] == center[-1]
    assert np.allclose(scale, 1.25+.2j)


def test_refuse_misaligned_and_clipped_inputs():
    meta, wide, native = fixture()
    with pytest.raises(ValueError, match="timeline"):
        crop.recrop(meta, wide, native[1:])
    meta["observations"][0]["landmarks"]["center"][0] += 100
    with pytest.raises(ValueError, match="margin"):
        crop.recrop(meta, wide, native)


def test_no_output_by_default_and_no_prompts_in_export(tmp_path):
    meta, wide, native = fixture()
    session = tmp_path/"archive"/"session-1"
    take = session/"take-0"
    take.mkdir(parents=True)
    meta.update(session=1, index=0, accepted=True, mode="silent", split="train", phrase="PRIVATE")
    (take/"metadata.json").write_text(json.dumps(meta))
    wide.tofile(take/"wide.gray")
    native.tofile(take/"native.gray")
    before = {f: f.read_bytes() for f in take.iterdir()}
    stats = crop.study(session,1)
    assert "PRIVATE" not in json.dumps(stats)
    assert before == {f: f.read_bytes() for f in take.iterdir()}
    with pytest.raises(ValueError, match="outside"):
        crop.study(session, 1, session/"derived")
    out = tmp_path/"derived"
    assert crop.study(session, 1, out) == stats
    assert (out/"0.gray").read_bytes() == native.tobytes()
    assert set(p.name for p in out.iterdir()) == {"summary.json", "0.gray"}
