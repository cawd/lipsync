import io
import json
import tarfile

import pytest

pytest.importorskip("torch")
from prime.personal_pack import archive
from prime.personal_report import render
from prime.personal_study import folds


def examples():
    return [(f"private target {i}", bytes([i])) for i in range(40)]


def test_one_validation_prediction_per_calibration_and_no_correction_leaks():
    checks = []
    for training, evaluation in folds():
        assert len(training) == 26
        assert len(evaluation) == 6
        assert set(training).isdisjoint(evaluation)
        assert set(range(18, 32)) <= set(training)
        checks.extend(evaluation)
    assert sorted(checks) == list(range(18))


def test_archive_never_sends_selection_or_later_examples():
    rows = examples()
    blob = archive(rows[:32], rows[32:38], rows[38:] + [("extra", b"other")])
    with tarfile.open(fileobj=io.BytesIO(blob)) as package:
        assert package.getnames() == [f"{i}.gray" for i in range(32)] + ["targets.json"]
        assert json.loads(package.extractfile("targets.json").read()) == [r[0] for r in rows[:32]]
        assert all(member.mode == 0o600 for member in package)
    rows[19] = (rows[0][0], rows[19][1])
    with pytest.raises(ValueError):
        archive(rows[:32], rows[32:38], rows[38:])


def test_only_aggregate_fields_render():
    page = render([json.dumps(dict(method="wide", total=dict(words=116, errors=23, exact=10),
                                   prediction="should never render", reference="sensitive"))], True)
    assert "23 errors" in page and "10/18 exact" in page
    assert "should never render" not in page and "sensitive" not in page
    assert "refresh" not in page


def test_personal_comparison_includes_messages_without_exposing_text(tmp_path):
    from prime.personal_report import field_check
    scores = {key: dict(clips=clips, words=words, raw=dict(errors=4, exact=2),
                        text="not for publication") for key,clips,words in
              [("calibration",6,38),("practice",6,41),("later",5,40)]}
    for file in ("research", "quick", "scores"):
        (tmp_path/(file+".json")).write_text(json.dumps(dict(cohorts=scores)))
    (tmp_path/"dual.json").write_text(json.dumps(dict(original=scores, withQuick=scores, withResearch=scores)))
    html = field_check(tmp_path)
    assert "Personal + Quick" in html and "6/17" in html and "<b>12</b>" in html
    assert "not for publication" not in html
    scores["later"]["words"] = 41
    (tmp_path/"quick.json").write_text(json.dumps(dict(cohorts=scores)))
    with pytest.raises(ValueError):
        field_check(tmp_path)
